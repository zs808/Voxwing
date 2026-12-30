import AppKit
import FinchEngine
import Foundation
import UniformTypeIdentifiers

struct Answer: Identifiable {
    struct Source {
        let meeting: UUID
        let line: UUID
    }

    let id = UUID()
    let question: String
    let response: String
    let references: [UUID]
    let author: String
    let sources: [String: Source]

    init(question: String, response: String, records: [Meeting], author: String) {
        self.question = question
        self.response = response
        self.references = records.map(\.id)
        self.author = author
        // Model output is untrusted. Only turn an exact, unambiguous timestamp
        // from the submitted transcript into a local navigation target.
        let requested = Set(response.matches(of: /\[M[0-9]+ [0-9]+:[0-9]{2}(?::[0-9]{2})?\]/).map { String($0.0) })
        var matches: [String: Source] = [:]
        var ambiguous: Set<String> = []
        if !requested.isEmpty {
            for (index, record) in records.enumerated() {
                for phrase in record.utterances {
                    let label = "[M\(index + 1) \(record.transcriptTime(phrase.start))]"
                    guard requested.contains(label) else { continue }
                    if matches[label] != nil { ambiguous.insert(label) }
                    matches[label] = Source(meeting: record.id, line: phrase.id)
                }
            }
        }
        self.sources = matches.filter { !ambiguous.contains($0.key) }
    }
}

struct AnalysisChoice {
    var writer: Writer
    var attachAudio = false
    var includeNotes = false
    var templateID: RecapTemplates.ID
    var template: NoteTemplate { templateID.style }
    let originalTitle: String?
    var title: String
    var automaticTitle: Bool

    var useModelTitle: Bool { writer != .extracts && automaticTitle }

    init(_ preferences: Preferences, for note: Meeting? = nil) {
        writer = note?.localOnly == true && !preferences.writer.isLocal ? .extracts : preferences.writer
        templateID = preferences.recapTemplates.preferred
        originalTitle = note?.title
        title = note?.title ?? ""
        automaticTitle = note.map(preferences.titlePolicy.generatesTitle) ?? false
    }

    func apply(_ recap: Recap, to meeting: inout Meeting) {
        // A rename made in Meeting Details while the model was running wins.
        let replacement = useModelTitle ? recap.proposedTitle : (title == originalTitle ? nil : title.nonEmpty)
        let rename = meeting.title == originalTitle && replacement != nil && replacement != meeting.title
        meeting.replaceRecap(recap, renamingTo: rename ? replacement : nil)
        if rename { meeting.defaultTitle = false }
    }

    var mode: Disclosure {
        if writer.supportsAudio && attachAudio { return .audio }
        return writer.isLocal ? .device : .transcript
    }
}

extension Workspace {
    func refreshModels() async {
        let locale = preferences.speech
        async let languages = LocalSpeech.locales()
        async let status = LocalSpeech.status(for: locale)
        var available: Set<VoiceModel> = []
        for model in VoiceModel.allCases where await voices.isInstalled(model) { available.insert(model) }
        installed = available
        localeList = await languages
        let actual = await status
        if preferences.locale == locale.locale { speechStatus = actual }
    }

    /// The only model installation entry point, reached from a confirmed Settings action.
    func install(_ model: VoiceModel?) {
        guard !demo, installing == nil else { return }
        let speech = preferences.speech
        installing = model?.rawValue ?? speech.locale
        installProgress = 0
        installJob = Task { [self] in
            defer { installing = nil; installJob = nil }
            do {
                if let model {
                    try await voices.install(model) { [weak self] value in
                        Task { @MainActor in
                            if self?.installing == model.rawValue { self?.installProgress = value }
                        }
                    }
                } else { try await LocalSpeech.install(speech) }
                await refreshModels()
                notify(String(localized: "Available for use on this Mac."))
            } catch {
                report(error)
                await refreshModels()
            }
        }
    }

    func importPanel() {
        activate()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .plainText] + ["vtt", "srt", "md", "opus", "m4a", "webm"].compactMap {
            UTType(filenameExtension: $0)
        }
        panel.prompt = String(localized: "Choose")
        panel.begin { [weak self] response in
            if response == .OK { self?.importURLs(panel.urls) }
        }
    }

    /// File picker, drops and Finder opens share the same per-recording choice.
    func importURLs(_ urls: [URL]) {
        guard hasBooted, vault != nil, !screenLocked else { return }
        let files = urls.filter(\.isFileURL)
        if !demo, sheet == nil, files.count == 1, let source = files.first,
           !TranscriptInput.extensions.contains(source.pathExtension.lowercased()) {
            sheet = .importRecording(source)
        } else {
            // A single confirmation never covers a batch or another pending import.
            processImports(files)
        }
    }

    func confirmImport(_ source: URL, choice: ImportChoice) {
        guard case .importRecording(let pending) = sheet, pending == source,
              !demo, !screenLocked, hasBooted, vault != nil, choice.canImport else { return }
        do {
            let plan = try choice.plan(in: preferences, contacts: knownVoices, speakersInstalled: installed.contains(.speakers))
            sheet = nil
            processImports([source], plan: plan, participants: choice.participants)
        } catch { report(error) }
    }

    /// Read the user-selected file, before conversion or compression creates a
    /// new file in the vault. Some volumes provide only a modification date.
    static func recordingFileDate(_ source: URL) throws -> Date {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let metadata = try source.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        guard let date = metadata.creationDate ?? metadata.contentModificationDate else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: source])
        }
        return date
    }

    private func processImports(_ urls: [URL], plan: ImportPlan? = nil, participants: MeetingParticipants = .init()) {
        guard hasBooted, !screenLocked, let vault else { return }
        let snapshot = plan?.primary.options ?? preferences.forWorkflow(preferences.workflow.imported)
        var importedRecording = false
        for source in urls where source.isFileURL {
            let ext = source.pathExtension.lowercased()
            let title = source.deletingPathExtension().lastPathComponent
            if TranscriptInput.extensions.contains(ext) {
                do {
                    let parsed = try TranscriptInput.file(source).parse()
                    saveTranscript(parsed, title: "", date: .now, summarizeOnImport: snapshot.workflow.imported.summarize)
                } catch { report(error) }
                continue
            }
            let recordedAt: Date
            do { recordedAt = try Self.recordingFileDate(source) }
            catch { report(error); continue }
            var note = Meeting(title: title, origin: .imported, appName: ext.uppercased(), startedAt: recordedAt)
            note.audioImportedAt = .now
            participants.apply(to: &note, contacts: knownVoices)
            note.defaultTitle = true
            note.state = .interrupted
            guard insert(note) else { continue }
            importedRecording = true
            let id = note.id
            show(id, tab: plan == nil && snapshot.workflow.imported.summarize ? .summary : .transcript)
            run(id, String(localized: "Importing audio")) { [self] in
                let references = plan?.primary.references ?? []
                if !references.isEmpty { referenceJobs.insert(id) }
                defer { referenceJobs.remove(id) }
                let url = vault.audio(.imported, for: id)
                do {
                    let length = try await AudioFiles.normalize(source, to: url)
                    change(id) {
                        $0.tracks = [.imported]
                        $0.duration = length
                        $0.state = .ready
                    }
                } catch {
                    if meeting(id)?.notes.isEmpty == true {
                        try vault.erase(id)
                        clearPendingChanges(id)
                        try? index?.delete(id)
                        meetings.removeAll { $0.id == id }
                        if selectedID == id { destination = .library }
                    }
                    throw error
                }
                try Task.checkCancellation()
                try await prepareTracks(id, settings: snapshot)
                if let plan {
                    let options = plan.primary.options
                    guard !demo, !screenLocked else { throw WorkflowError.unavailable }
                    guard references.isEmpty || (preferences.matchVoices && references.allSatisfy(knownVoices.containsEnrollment))
                    else { throw IntelligenceFailure.privacy }
                    do {
                        try await analyzeImport(id, options: options,
                            engine: plan.primary.mode == .recap ? nil : plan.primary.engine,
                            names: references.map(\.name), recapEngine: plan.recap, alignment: plan.alignment)
                    } catch {
                        if !Task.isCancelled, !vault.hasPendingTranscript(id) {
                            try await compressTracks(id, settings: options)
                        }
                        throw error
                    }
                    try await compressTracks(id, settings: options)
                    try cleanupAfterSuccess(id)
                } else {
                    try await compressTracks(id, settings: snapshot)
                    try await finishLocally(id, cues: [], settings: snapshot)
                }
            }
        }
        // A prior text import or recording edit can be at the top regardless
        // of its date. Restore the vault's chronological order once per batch.
        if importedRecording { meetings.sort { $0.startedAt > $1.startedAt } }
    }

    func analyzeImport(_ id: UUID, options: Preferences, engine: NotebookIntelligence?,
                       names: [String] = [], recapEngine: NotebookIntelligence,
                       alignment: SpeakerMergePlan? = nil) async throws {
        try Task.checkCancellation()
        guard !demo, !screenLocked, let vault, let note = meeting(id), !note.localOnly, note.origin == .imported,
              note.utterances.isEmpty, note.recap.isEmpty else { throw WorkflowError.unavailable }
        let flow = options.workflow.imported
        guard flow.transcribe != .off else { return }
        let raw: TranscriptDraft
        if let engine {
            raw = try await engine.transcribe(note, vault: vault, clipSize: Double(options.transcriptionSeconds),
                enhanced: options.workflow.transcriptionEnhanced, labelSpeakers: flow.separate,
                continuePairs: options.continuePairs,
                preview: engine.supportsTranscriptPreview ? startPreview(note, names: names, labels: flow.separate) : nil,
                progress: progress(id))
        } else {
            raw = try await localDraft(note, preferences: options, cues: [])
        }
        try Task.checkCancellation()
        guard !screenLocked, let current = meeting(id), !current.localOnly, current.utterances.isEmpty,
              current.speakers == note.speakers, current.recap == note.recap else { throw WorkflowError.edited }
        // Commit the raw transcript before starting the one selected alignment method.
        updateTranscript(id, raw, complete: false)
        let contacts = knownVoices
        var match = false
        var draft = raw
        var merges: [String: String] = [:]
        var breakdown: SpeakerMergeBreakdown?
        switch flow.separate ? alignment : nil {
        case .local:
            if flow.merge == .automatic && !flow.clusterLocally(raw.speakers, installed: true, separate: true) {
                break
            }
            guard installed.contains(.speakers) else { throw WorkflowError.edited }
            match = options.matchVoices && preferences.matchVoices
            draft = try await FileTranscriber(voices: voices).refine(raw.applying(to: note), vault: vault,
                separateSpeakers: true, profiles: match ? contacts : [], wordTracks: raw.wordTracks,
                enhancedVoices: options.workflow.voicesEnhanced, progress: progress(id))
            draft.warnings += raw.warnings
            guard installed.contains(.speakers) else { throw WorkflowError.edited }
        case .astra(let selected):
            let result = try await compareWithAstra(raw.applying(to: note), engine: selected, vault: vault,
                                                    enhanced: options.workflow.voicesEnhanced)
            merges = result.merges
            breakdown = result.breakdown
        case nil: break
        }
        try Task.checkCancellation()
        guard !screenLocked, let latest = meeting(id), !latest.localOnly, latest.utterances == raw.utterances,
              latest.speakers == raw.speakers, latest.recap == note.recap,
              !match || (contacts.sameEnrollments(as: knownVoices) && preferences.matchVoices) else { throw WorkflowError.edited }
        updateTranscript(id, draft, savePrevious: raw.utterances != draft.utterances || raw.speakers != draft.speakers)
        if !merges.isEmpty {
            change(id) { $0.applySpeakerMerges(merges, breakdown: breakdown) }
            vectors[id] = nil
        }
        try await matchRemainingVoices(id, settings: options)
        try await classifyBackgroundNoise(id, settings: options)
        if try await checkBoundary(id, settings: options, engine: recapEngine) { return }
        guard flow.summarize, preferences.workflow.imported.summarize, let prepared = meeting(id) else { return }
        change(id) { $0.recap = LocalExtract.recap(for: prepared) }
        guard let saved = meeting(id) else { return }
        let choice = AnalysisChoice(options, for: saved)
        let summary = options.recapOptions(mode: .transcript, generateTitle: choice.useModelTitle)
        let recap = try await recapEngine.summarize(saved, options: summary, progress: progress(id))
        try Task.checkCancellation()
        guard !screenLocked, let final = meeting(id), !final.localOnly, final.recap == saved.recap,
              final.utterances == saved.utterances, final.speakers == saved.speakers else { throw WorkflowError.edited }
        guard !recap.isEmpty else { throw IntelligenceFailure.noContent }
        change(id) { choice.apply(recap, to: &$0) }
    }

    func prepareTracks(_ id: UUID, settings: Preferences) async throws {
        guard let note = meeting(id), let vault else { throw WorkflowError.unavailable }
        let flow = settings.workflow.file(for: note)
        guard flow.measuresAudio, note.recordingEdit == nil, !isRecordingSource(id) else { return }
        for track in note.tracks {
            try Task.checkCancellation()
            guard !screenLocked else { throw CancellationError() }
            if vault.hasEnhancedAudio(track, for: id) { continue }
            busy[id] = flow.enhance == .off ? String(localized: "Checking audio quality")
                : String(localized: "Analyzing and balancing speech")
            do {
                let report = try await SpeechEnhancement.process(vault.audio(track, for: id),
                    to: vault.enhancedAudio(track, for: id), mode: flow.enhance)
                try Task.checkCancellation()
                let enhanced = vault.hasEnhancedAudio(track, for: id)
                change(id) {
                    if $0.audioQuality == nil { $0.audioQuality = [:] }
                    $0.audioQuality?[track.rawValue] = Meeting.TrackQuality(range: report.range,
                        quietFraction: report.quietFraction, enhanced: enhanced)
                }
            } catch {
                try Task.checkCancellation()
                change(id) { $0.warn(String(localized: "Audio analysis failed. Using the original track.")) }
            }
        }
    }

    func compressTracks(_ id: UUID, settings: Preferences) async throws {
        guard let note = meeting(id), let vault,
              note.recordingEdit == nil, !isRecordingSource(id),
              settings.workflow.file(for: note).shouldArchive(seconds: note.duration) else { return }
        // Don't change the audio fingerprint beneath a resumable transcript.
        guard !vault.hasPendingTranscript(id) else { return }
        busy[id] = String(localized: "Compressing audio")
        for track in note.tracks {
            var sources = [vault.audio(track, for: id)]
            if vault.hasEnhancedAudio(track, for: id) { sources.append(vault.audio(track, for: id, enhanced: true)) }
            for url in sources where url.pathExtension == "caf" {
                try Task.checkCancellation()
                // A previous run may already have archived this track while retaining the original.
                if FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("m4a").path) { continue }
                do {
                    try await AudioCompression.archive(url, kbps: settings.compressionKbps, keepOriginal: settings.keepOriginal)
                } catch {
                    try Task.checkCancellation()
                    change(id) { $0.warn(String(localized: "Compression failed. The original audio was kept.")) }
                }
            }
        }
    }

    func importText(_ content: String, title: String, type: String = "txt", fromFile: Bool = false) throws {
        let note = try TextImport.parse(content, title: title.nonEmpty ?? String(localized: "Pasted transcript"), extension: type)
        saveTranscript(note, title: fromFile ? "" : title, date: .now, summarizeOnImport: preferences.workflow.imported.summarize)
    }

    @discardableResult
    func saveTranscript(_ parsed: Meeting, title: String, date: Date, summarizeOnImport: Bool) -> Bool {
        guard !screenLocked, vault != nil, parsed.origin == .imported,
              parsed.tracks.isEmpty, !parsed.utterances.isEmpty else { return false }
        var note = parsed
        note.title = title.nonEmpty ?? parsed.title
        note.defaultTitle = title.nonEmpty == nil
        if let start = note.transcriptClockStart {
            note.startedAt = Calendar.current.date(bySettingHour: start / 3600, minute: start / 60 % 60,
                                                   second: start % 60, of: date) ?? date
        } else {
            note.startedAt = date
        }
        if summarizeOnImport { note.recap = LocalExtract.recap(for: note) }
        guard insert(note) else { return false }
        show(note.id, tab: summarizeOnImport ? .summary : .transcript)
        if summarizeOnImport, !demo, preferences.writer.isLocal, preferences.writer != .extracts {
            summarize(note.id, choice: AnalysisChoice(preferences, for: note))
        }
        return true
    }

    func run(_ id: UUID, _ label: String, journal existing: RequestJournal? = nil,
             operation: @escaping @MainActor () async throws -> Void) {
        guard jobs[id] == nil else { notify(String(localized: "This meeting already has a task running.")); return }
        let jobID = UUID()
        jobIDs[id] = jobID
        busy[id] = label
        let journal = existing ?? (meeting(id) == nil ? nil : vault.map { RequestJournal(vault: $0, id: id) })
        requestJournals[id] = journal
        jobs[id] = Task {
            defer {
                if jobIDs[id] == jobID {
                    previews[id] = nil
                    requestJournals[id] = nil
                    if journal?.writeFailed == true { notify(String(localized: "Could not save all request details.")) }
                    busy[id] = nil
                    jobs[id] = nil
                    jobIDs[id] = nil
                }
            }
            do {
                guard let journal else { try await operation(); return }
                try await ModelRequest.$observe.withValue({ journal.record($0) }) {
                    try await PendingTranscription.$began.withValue({ journal.began($0) }) {
                        try await PendingTranscription.$assembled.withValue({ journal.assembled($0) }) {
                            try await operation()
                        }
                    }
                }
            }
            catch {
                if !Task.isCancelled {
                    if journal?.transcribing == true, vault?.hasPendingTranscript(id) == true {
                        notify(String(localized: "Transcription paused. Open the meeting to retry unfinished clips."),
                               icon: "exclamationmark.triangle")
                        return
                    }
                    if meeting(id) != nil { change(id) { $0.warn(error.localizedDescription) } }
                    report(error)
                }
            }
        }
    }

    func cancel(_ id: UUID) {
        previews[id] = nil
        pendingVoiceSessions[id]?.revoke()
        guard let job = jobs[id] else { return }
        busy[id] = String(localized: "Cancelling…")
        job.cancel()
    }

    func progress(_ id: UUID) -> NotebookIntelligence.Progress {
        let token = jobIDs[id]
        return { [weak self] status in
            await MainActor.run {
                guard let self, self.jobIDs[id] == token, self.jobs[id]?.isCancelled == false else { return }
                self.busy[id] = status
            }
        }
    }

    func transcribe(_ id: UUID, with writer: Writer? = nil) {
        guard let note = meeting(id), note.state != .recording, let vault, !demo else { return }
        let snapshot = preferences.forWorkflow(preferences.workflow.file(for: note))
        run(id, String(localized: "Preparing transcript")) { [self] in
            let draft: TranscriptDraft
            if let writer {
                var options = snapshot
                options.writer = writer
                guard let configuration = try options.configuration() else { return }
                let engine = NotebookIntelligence(config: configuration, uploadKbps: options.uploadKbps)
                let raw = try await engine.transcribe(note, vault: vault, clipSize: Double(options.transcriptionSeconds),
                    enhanced: options.workflow.transcriptionEnhanced, continuePairs: options.continuePairs,
                    preview: engine.supportsTranscriptPreview ? startPreview(note) : nil, progress: progress(id))
                draft = try await refineModelDraft(note, draft: raw, settings: options, cues: [])
            } else {
                draft = try await localDraft(note, preferences: snapshot, cues: [])
            }
            try Task.checkCancellation()
            guard let current = meeting(id), current.utterances == note.utterances, current.speakers == note.speakers,
                  current.recap == note.recap
            else { throw WorkflowError.edited }
            let excerpt = snapshot.workflow.file(for: note).summarize && preferences.workflow.file(for: note).summarize
            updateTranscript(id, draft, replacing: true, createExcerpt: excerpt)
            if try await classifyBackgroundNoise(id, settings: snapshot) > 0, excerpt {
                change(id) { $0.recap = LocalExtract.recap(for: $0) }
            }
            notify(String(localized: "Transcript updated"))
            try cleanupAfterSuccess(id)
        }
    }

    func localDraft(_ note: Meeting, preferences options: Preferences, cues: [SpeakerCue]) async throws -> TranscriptDraft {
        guard let vault else { throw WorkflowError.unavailable }
        return try await FileTranscriber(voices: voices).process(
            note, vault: vault, engine: options.parakeet ? .parakeet : .apple,
            settings: options.speech, separateSpeakers: options.speakerSeparation && preferences.speakerSeparation,
            profiles: options.matchVoices && preferences.matchVoices ? knownVoices : [],
            cues: cues, removeEcho: options.removeEcho, enhancedText: options.workflow.transcriptionEnhanced,
            enhancedVoices: options.workflow.voicesEnhanced, progress: progress(note.id))
    }

    func updateTranscript(_ id: UUID, _ draft: TranscriptDraft, replacing: Bool = false, complete: Bool = true,
                          savePrevious: Bool = false, createExcerpt: Bool = false) {
        if meetingVoiceCache?.meetingID == id { meetingVoiceCache = nil }
        previews[id] = nil
        vectors[id] = draft.enrollmentVectors
        change(id) { note in
            if savePrevious { note.saveTranscriptRevision() }
            if replacing { note.prepareForNewTranscript() }
            note = draft.applying(to: note)
            if replacing && createExcerpt { note.recap = LocalExtract.recap(for: note) }
            note.transcriptComplete = complete && note.warnings.isEmpty && !draft.utterances.isEmpty
            note.state = .ready
        }
        resetTranscriptView(for: id)
        if !dirty.contains(id) { requestJournals[id]?.committed() }
        answers[id] = nil
        answers[libraryChat] = nil
    }

    func restoreTranscript(_ id: UUID) {
        guard jobs[id] == nil, session?.id != id else { return }
        if let current = meeting(id), current.canUndoRegroup {
            var restored = current
            restored.restoreTranscript()
            do {
                try commitGrouping(restored, replacing: current)
                if destination == .meeting(id) { findText = "" }
                notify(current.canUndoAudit ? String(localized: "Listening review undone") :
                       String(localized: "Restored the version before regrouping"))
            } catch { report(error) }
            return
        }
        change(id) { $0.restoreTranscript() }
        resetTranscriptView(for: id)
        vectors[id] = nil
        answers[id] = nil
        answers[libraryChat] = nil
        if destination == .meeting(id) { findText = "" }
        notify(String(localized: "Restored transcript and summary"))
    }

    /// Local fallback never resolves a cloud provider or sends audio.
    func completeLocalTranscript(_ id: UUID, cues: [SpeakerCue], options: Preferences) async throws {
        guard let note = meeting(id) else { return }
        let flow = options.workflow.file(for: note)
        guard flow.needsLocalPass(note) else {
            if !note.utterances.isEmpty, note.recap.isEmpty, !note.utterances.contains(where: \.edited),
               options.speakerSeparation, preferences.speakerSeparation, installed.contains(.speakers) {
                let draft = try await refineModelDraft(note, settings: options, cues: cues)
                try Task.checkCancellation()
                guard let current = meeting(id), current.utterances == note.utterances,
                      current.speakers == note.speakers, current.recap == note.recap else { throw WorkflowError.edited }
                updateTranscript(id, draft, complete: false, savePrevious: true)
            }
            return
        }
        let canTranscribe = options.parakeet ? installed.contains(.parakeet) && preferences.parakeet
            : await LocalSpeech.status(for: options.speech) == .installed
        try Task.checkCancellation()
        if canTranscribe, !note.tracks.isEmpty {
            do {
                let draft = try await localDraft(note, preferences: options, cues: cues)
                try Task.checkCancellation()
                if let current = meeting(id), current.utterances == note.utterances,
                   current.speakers == note.speakers, current.recap == note.recap, current.recap.isEmpty {
                    updateTranscript(id, draft, savePrevious: !note.utterances.isEmpty)
                }
            } catch {
                try Task.checkCancellation()
                change(id) { $0.warn(error.localizedDescription) }
            }
        } else if note.utterances.isEmpty && !note.tracks.isEmpty {
            change(id) { $0.warn(String(localized: "Audio saved. Choose Transcribe to use an audio model, or enable speech in Settings.")) }
        }
    }

    func finishLocally(_ id: UUID, cues: [SpeakerCue], settings: Preferences? = nil) async throws {
        guard let note = meeting(id) else { return }
        let options = settings ?? preferences.forWorkflow(preferences.workflow.file(for: note))
        try await completeLocalTranscript(id, cues: cues, options: options)
        try await matchRemainingVoices(id, settings: options)
        try await classifyBackgroundNoise(id, settings: options)
        try Task.checkCancellation()
        guard let result = meeting(id), !result.utterances.isEmpty else { return }
        if try await checkBoundary(id, settings: options, engine: nil) { return }
        if options.workflow.file(for: result).summarize, preferences.workflow.file(for: result).summarize, result.recap.isEmpty {
            change(id) { $0.recap = LocalExtract.recap(for: result) }
            if options.writer.isLocal, options.writer != .extracts {
                try await generateRecap(id, choice: AnalysisChoice(options, for: result), preferences: options)
            }
        }
        try cleanupAfterSuccess(id)
    }

    func cleanupAfterSuccess(_ id: UUID) throws {
        guard preferences.lifetime == .onTranscript, vault?.hasPendingTranscript(id) == false, let note = meeting(id),
              note.recordingEdit == nil, note.splitSuggestion == nil, !isRecordingSource(id),
              !note.utterances.isEmpty, !note.tracks.isEmpty, note.state == .ready,
              note.transcriptComplete == true, note.warnings.isEmpty, persist(id) else { return }
        try eraseAudio(id)
    }

    func summarize(_ id: UUID, choice: AnalysisChoice) {
        let options = preferences
        run(id, String(localized: "Writing recap")) { [self] in
            try await generateRecap(id, choice: choice, preferences: options)
            if !dirty.contains(id) { notify(String(localized: "Recap saved")) }
        }
    }

    func generateRecap(_ id: UUID, choice: AnalysisChoice, preferences settings: Preferences,
                       engine: NotebookIntelligence? = nil) async throws {
        guard let note = meeting(id), note.state != .recording, let vault else { throw WorkflowError.unavailable }
        if demo && choice.writer != .extracts { throw IntelligenceFailure.privacy }
        var config = settings
        config.writer = choice.writer
        let summary: Recap
        if let intelligence = try engine ?? config.configuration().map({ NotebookIntelligence(config: $0, uploadKbps: config.uploadKbps) }) {
            let options = config.recapOptions(mode: choice.mode, selection: choice.templateID, includeNotes: choice.includeNotes,
                                              clipSize: Double(config.audioClipSeconds), generateTitle: choice.useModelTitle)
            var tracks: [AudioFiles.RenderedTrack] = []
            defer { tracks.forEach { $0.cleanUp() } }
            if choice.mode == .audio {
                for track in note.tracks {
                    tracks.append(try await AudioFiles.resolved(note, track: track, vault: vault))
                }
            }
            let files = tracks.map(\.url)
            summary = try await intelligence.summarize(note, options: options, audio: files, progress: progress(id))
        } else {
            summary = LocalExtract.recap(for: note)
        }
        try Task.checkCancellation()
        guard let current = meeting(id), current.recap == note.recap, current.speakers == note.speakers,
              current.utterances == note.utterances, !choice.includeNotes || current.notes == note.notes
        else { throw WorkflowError.edited }
        guard !summary.isEmpty else { throw IntelligenceFailure.noContent }
        change(id) { choice.apply(summary, to: &$0) }
    }

    func ask(_ prompt: String, id: UUID, about records: [Meeting], with writer: Writer, notes: Bool) {
        let settings = preferences
        guard let question = prompt.nonEmpty, !records.isEmpty, !demo || writer == .extracts,
              records.allSatisfy({ candidate in
                  guard let current = meeting(candidate.id), current.state != .recording else { return false }
                  return writer.isLocal || !current.localOnly
              }) else { return }
        run(id, String(localized: "Looking through your meetings")) { [self] in
            var config = settings
            config.writer = writer
            let response: String
            try Task.checkCancellation()
            if let model = try config.configuration() {
                let engine = NotebookIntelligence(config: model)
                response = try await engine.ask(question, about: records, mode: writer.isLocal ? .device : .transcript,
                                                includeNotes: notes, progress: progress(id))
            } else {
                let matches = LocalExtract.relatedLines(question: question, in: records)
                response = matches.compactMap { meetingID, line -> String? in
                    guard let n = records.firstIndex(where: { $0.id == meetingID }) else { return nil }
                    let who = records[n].turnLabel(line, shorts: records[n].shortTurnIDs)
                    return "[M\(n + 1) \(records[n].transcriptTime(line.start))] \(who): \(line.text)"
                }.joined(separator: "\n\n").nonEmpty ?? String(localized: "No matching transcript passages. Try a name or a phrase from the call.")
            }
            try Task.checkCancellation()
            guard records.allSatisfy({ candidate in
                guard let current = meeting(candidate.id) else { return false }
                return writer.isLocal || !current.localOnly
            }) else { throw WorkflowError.edited }
            let answer = Answer(question: question, response: response, records: records, author: writer.title)
            answers[id, default: []].append(answer)
        }
    }

    enum WorkflowError: LocalizedError {
        case edited, unavailable, unsaved
        var errorDescription: String? {
            switch self {
            case .edited: String(localized: "This meeting changed while processing. Your edits have been preserved. Run the operation again.")
            case .unavailable: String(localized: "Unlock your notebook first.")
            case .unsaved: String(localized: "Some changes could not be saved.")
            }
        }
    }
}
