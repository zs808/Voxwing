import AVFoundation
import FinchEngine
import SwiftUI

/// Playback is local and transient. A contact's embedding cannot be played as audio.
@MainActor @Observable
final class VoiceReferencePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var contactID: UUID?
    @ObservationIgnored private var player: AVAudioPlayer?

    func toggle(_ person: KnownVoice) throws {
        let wasPlaying = contactID == person.id
        stop()
        guard !wasPlaying, let data = person.referenceMP3 else { return }
        let next = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue)
        next.delegate = self
        guard next.play() else { throw AudioFiles.Failure.conversion }
        player = next
        contactID = person.id
    }

    func stop() {
        player?.delegate = nil
        player?.stop()
        player = nil
        contactID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(ObjectIdentifier(player))
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finished(ObjectIdentifier(player))
    }

    private nonisolated func finished(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let current = self?.player, ObjectIdentifier(current) == id else { return }
            self?.stop()
        }
    }
}

struct VoiceDirectory: View {
    @Bindable var app: Workspace
    @State private var filter = ""
    @State private var editing: KnownVoice?
    @State private var managing: KnownVoice?
    @State private var coverage: [UUID: VoiceQuality.Summary] = [:]
    @State private var source: Meeting?
    @State private var filling: Task<Void, Never>?
    @State private var status = ""
    private var preview: VoiceReferencePlayer { app.referencePlayer }

    private var people: [KnownVoice] {
        app.knownVoices.filter { filter.trimmed.isEmpty || $0.displayName.localizedStandardContains(filter.trimmed) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        let missing = app.knownVoices.filter { $0.referenceMP3 == nil }
        Section(String(localized: "Voice contacts")) {
            HStack {
                enrollmentMenu
                Spacer()
                if filling != nil {
                    ProgressView().controlSize(.small)
                    Text(status).font(.callout.monospacedDigit())
                    Button(String(localized: "Cancel")) { filling?.cancel() }
                } else if !missing.isEmpty {
                    Button(String(format: String(localized: "Fill missing references (%@)"), "\(missing.count)"),
                           systemImage: "waveform.badge.plus") { fill(missing) }
                        .disabled(app.demo || app.voiceStorageError || AudioCompression.lame == nil)
                }
            }
            if !missing.isEmpty && AudioCompression.lame == nil {
                Hint(String(localized: "Install LAME to create voice references."))
            } else if !status.isEmpty && filling == nil {
                Hint(status)
            }
            directory
        }
        .task(id: app.knownVoices) {
            let snapshot = app.knownVoices
            let values = await Self.assess(snapshot)
            if !Task.isCancelled { coverage = values }
        }
        .onDisappear { preview.stop(); filling?.cancel() }
        .onChange(of: app.screenLocked) { if app.screenLocked { filling?.cancel() } }
        .onChange(of: filter) { _, _ in preview.stop() }
        .onChange(of: app.knownVoices) { _, _ in preview.stop() }
        .sheet(item: $editing) { person in
            VoiceContactEditor(app: app, original: person)
        }
        .sheet(item: $managing) { person in
            VoiceSampleManager(app: app, original: person)
        }
        .sheet(item: $source) { note in
            VoiceEnrollmentSheet(app: app, note: note)
        }
    }

    private var enrollmentMenu: some View {
        Menu(String(localized: "Add voices from meeting"), systemImage: "person.crop.circle.badge.plus") {
            let available = app.meetings.filter { !$0.tracks.isEmpty && $0.state != .recording &&
                $0.speakers.contains(where: { $0.isIndividual && !$0.name.trimmed.isEmpty }) }
            if available.isEmpty { Text(String(localized: "Name a speaker in this meeting first.")) }
            ForEach(available) { note in
                Button(note.title + " · " + note.startedAt.formatted(date: .abbreviated, time: .shortened)) {
                    preview.stop()
                    source = note
                }
                    .disabled(app.busy[note.id] != nil)
            }
        }.disabled(app.demo || app.voiceStorageError || filling != nil)
    }

    @ViewBuilder private var directory: some View {
        if app.knownVoices.isEmpty {
            Hint(String(localized: "There are no saved voices on this Mac."))
        } else {
            Hint(String(localized: "Set one contact as yourself. Assigned to me uses saved voice matches and confirmed names, including in past meetings."))
            TextField(String(localized: "Search by name or department"), text: $filter)
            ForEach(people) { person in
                let selected = app.personalVoice?.id == person.id
                HStack {
                    Image(systemName: selected ? "person.crop.circle.badge.checkmark" : "person.wave.2").foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        HStack(spacing: 8) {
                            Text(person.displayName).fontWeight(.medium).lineLimit(2)
                            if selected {
                                Text(String(localized: "Me")).font(.caption.bold()).foregroundStyle(.tint)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12), in: .capsule)
                            }
                            Button(selected ? String(localized: "Unset") : String(localized: "Set as me")) {
                                do { try app.setPersonalVoice(selected ? nil : person.id) }
                                catch { app.report(error) }
                            }.buttonStyle(.borderless).font(.caption).fixedSize()
                                .disabled(app.demo || app.voiceStorageError || app.screenLocked)
                        }
                        if let info = coverage[person.id] {
                            Text(String(format: String(localized: "Coverage %@/100"), "\(info.score)") + " · " + info.advice)
                                .font(.caption).foregroundStyle(info.needsReview ? Color.orange : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Text(person.samples.count == 1 ? String(localized: "1 voice sample") :
                                 String(format: String(localized: "%@ voice samples"), "\(person.samples.count)"))
                            if let count = person.corrections?.count, count > 0 {
                                Text(String(format: String(localized: "Learned · %@"), count.formatted()))
                            }
                            if person.referenceMP3 != nil {
                                Text(String(localized: "Voice reference"))
                            } else {
                                Text(String(localized: "Voiceprint only"))
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if person.referenceMP3 != nil {
                        let playing = preview.contactID == person.id
                        Button(playing ? String(localized: "Stop") : String(localized: "Listen"),
                               systemImage: playing ? "stop.circle.fill" : "play.circle.fill") {
                            guard !app.screenLocked else { return }
                            if app.player.playing { app.player.pause() }
                            do { try preview.toggle(person) }
                            catch { app.report(error) }
                        }
                        .buttonStyle(.plain).labelStyle(.iconOnly).font(.title2).foregroundStyle(.tint)
                        .accessibilityLabel(String(format: playing ? String(localized: "Stop playing %@") :
                            String(localized: "Listen to %@’s voice reference"), person.displayName))
                        .help(playing ? String(localized: "Stop") : String(localized: "Listen to voice reference"))
                    } else {
                        Button(String(localized: "Fill reference from original recording"), systemImage: "waveform.badge.plus") {
                            fill([person])
                        }
                        .buttonStyle(.plain).labelStyle(.iconOnly).font(.title3).foregroundStyle(.tint)
                        .help(String(localized: "Fill reference from original recording"))
                        .disabled(filling != nil || app.demo || app.voiceStorageError || AudioCompression.lame == nil)
                    }
                    Button(String(localized: "Samples…")) { preview.stop(); managing = person }
                    Button(String(localized: "Edit…")) { preview.stop(); editing = person }
                    Button(String(localized: "Forget…"), role: .destructive) {
                        preview.stop()
                        app.confirmation = .voice(person.id)
                    }
                }
            }
            if app.knownVoices.contains(where: { $0.referenceMP3 == nil }) {
                Hint(String(localized: "Use the original recording to fill gaps. Existing references stay unchanged. Private recordings are skipped."))
            }
        }
        Hint(String(localized: "After editing voices, use More → Refresh from voice contacts. Your recording, transcript and confirmed names are kept."))
    }

    private func fill(_ people: [KnownVoice]) {
        guard filling == nil else { return }
        preview.stop()
        filling = Task {
            defer { filling = nil }
            do {
                let count = try await app.fillVoiceReferences(Set(people.map(\.id))) { index, total in
                    status = String(format: String(localized: "Reading audio %@/%@"), "\(index)", "\(total)")
                }
                status = String(format: String(localized: "Added %@ voice references."), "\(count)")
                if count < people.count {
                    status += " " + String(format: String(localized: "%@ skipped. Choose a clip with Add voices from meeting."),
                                           "\(people.count - count)")
                }
            } catch is CancellationError { status = "" }
            catch { status = error.localizedDescription }
        }
    }

    @concurrent private static func assess(_ people: [KnownVoice]) async -> [UUID: VoiceQuality.Summary] {
        var values: [UUID: VoiceQuality.Summary] = [:]
        for person in people where !Task.isCancelled {
            values[person.id] = VoiceQuality.assess(person, in: people)
        }
        return values
    }
}

enum CorrectionChange { case keep, undo, clear }

struct VoiceContactEditor: View {
    let app: Workspace
    let original: KnownVoice
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var department: String
    @State private var removeReference = false
    @State private var correctionChange: CorrectionChange = .keep
    @State private var error = ""

    init(app: Workspace, original: KnownVoice) {
        self.app = app
        self.original = original
        _name = State(initialValue: original.name)
        _department = State(initialValue: original.department ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Edit voice contact")).font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(String(localized: "Speaker name"))
                    TextField(String(localized: "Speaker name"), text: $name).labelsHidden()
                }
                GridRow {
                    Text(String(localized: "Department (optional)"))
                    TextField(String(localized: "Department (optional)"), text: $department).labelsHidden()
                }
            }
            if original.referenceMP3 != nil {
                Toggle(String(localized: "Delete the voice reference and keep local voiceprints"), isOn: $removeReference)
                    .toggleStyle(.checkbox)
            }
            if let count = original.corrections?.count, count > 0 {
                Picker(String(format: String(localized: "Learned · %@"), count.formatted()), selection: $correctionChange) {
                    Text(String(localized: "Keep")).tag(CorrectionChange.keep)
                    Text(String(localized: "Undo last update")).tag(CorrectionChange.undo)
                    if count > 1 { Text(String(localized: "Clear learned samples")).tag(CorrectionChange.clear) }
                }
                Hint(String(localized: "Original samples and reference audio are kept when clearing learned samples."))
            }
            Hint(String(localized: "Changes apply to future matches. Confirmed names in past meetings stay unchanged."))
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    do {
                        try app.editVoice(original, name: name, department: department, removeReference: removeReference,
                                          corrections: correctionChange)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(name.trimmed.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 410)
    }
}

extension Workspace {
    func editVoice(_ original: KnownVoice, name: String, department: String, removeReference: Bool = false,
                   corrections: CorrectionChange = .keep) throws {
        guard !screenLocked, let vault, !voiceStorageError, let name = name.nonEmpty,
              let index = knownVoices.firstIndex(of: original) else { throw WorkflowError.edited }
        var updated = knownVoices
        updated[index].name = String(name.prefix(120))
        updated[index].department = String(department.trimmed.prefix(80)).nonEmpty
        if removeReference { updated[index].referenceMP3 = nil; updated[index].referenceSample = nil }
        switch corrections {
        case .keep: break
        case .undo: updated[index].undoCorrection()
        case .clear: updated[index].corrections = nil
        }
        try vault.saveVoices(updated)
        knownVoices = updated
    }

    func compareWithAstra(_ note: Meeting, engine: NotebookIntelligence, vault: NotebookVault,
                          speakerLimit: Int? = nil, enhanced: Bool? = nil) async throws -> (merges: [String: String], breakdown: SpeakerMergeBreakdown) {
        let id = note.id
        let job = jobIDs[id]
        voiceComparisonStarted[id] = Date()
        defer { if jobIDs[id] == job { voiceComparisonStarted[id] = nil } }
        return try await engine.compareVoices(note, vault: vault, speakerLimit: speakerLimit,
            enhanced: enhanced ?? preferences.workflow.voicesEnhanced, progress: progress(id))
    }

    func alignSpeakers(_ id: UUID, using plan: SpeakerMergePlan, speakerLimit: Int? = nil) {
        guard let note = meeting(id), vault != nil, !demo, !screenLocked, note.state != .recording,
              note.speakers.count > 1, !note.tracks.isEmpty, !note.utterances.isEmpty else { return }
        let settings = preferences.forWorkflow(preferences.workflow.file(for: note))
        run(id, plan.status) { [self] in
            let count = try await alignSavedTranscript(note, plan: plan, settings: settings, speakerLimit: speakerLimit)
            guard count > 0 else {
                notify(String(localized: "No clear cross-clip matches. The transcript is unchanged."))
                return
            }
            notify(String(format: String(localized: "Merged %@ labels. %@ remain. Original numbers are kept."),
                          count.formatted(), (note.speakers.count - count).formatted()))
        }
    }

    /// Use the same identity-only operation for a saved transcript, a joined
    /// recording and a resumed capture. A recap engine alone grants no audio access.
    func alignWorkflowSpeakers(_ note: Meeting, job: RecordingWorkflow,
                               comparisonEngine: NotebookIntelligence?) async throws {
        guard job.flow.canMerge, note.speakers.count(where: \.canAlignByVoice) > 1 else { return }
        let plan: SpeakerMergePlan
        if job.flow.merge == .astra {
            guard let comparisonEngine, !note.localOnly else { return }
            guard job.settings.endpoint.acceptsAudio else { throw ModelError.audioUnsupported }
            plan = .astra(comparisonEngine)
        } else {
            guard job.flow.clusterLocally(note.speakers, installed: installed.contains(.speakers),
                                          separate: job.settings.speakerSeparation) else { return }
            plan = .local
        }
        busy[note.id] = plan.status
        _ = try await alignSavedTranscript(note, plan: plan, settings: job.settings, savePrevious: !job.replace)
    }

    /// Hydrate legacy piece origins for this comparison only. The meeting
    /// itself remains the snapshot used for stale-result and undo checks.
    func comparisonSource(_ note: Meeting) -> Meeting {
        guard var edit = note.recordingEdit, edit.pieces.contains(where: { $0.origin == nil }) else { return note }
        for i in edit.pieces.indices where edit.pieces[i].origin == nil {
            edit.pieces[i].origin = meeting(edit.pieces[i].source)?.origin
        }
        var source = note
        source.recordingEdit = edit
        return source
    }

    private func alignSavedTranscript(_ note: Meeting, plan: SpeakerMergePlan, settings: Preferences,
                                      speakerLimit: Int? = nil, savePrevious: Bool = true) async throws -> Int {
        let id = note.id
        try Task.checkCancellation()
        guard let vault, !screenLocked, !dirty.contains(id), meeting(id) == note else { throw WorkflowError.edited }
        let merges: [String: String]
        var breakdown: SpeakerMergeBreakdown?
        let enhanced = settings.workflow.voicesEnhanced
        let source = comparisonSource(note)
        switch plan {
        case .local:
            guard installed.contains(.speakers) else { throw WorkflowError.edited }
            let contacts = settings.matchVoices && preferences.matchVoices ? knownVoices : []
            merges = try await FileTranscriber(voices: voices).alignRecording(source, vault: vault, speakerLimit: speakerLimit,
                enhanced: enhanced, contacts: contacts)
            guard installed.contains(.speakers), contacts.isEmpty || (preferences.matchVoices && contacts.sameEnrollments(as: knownVoices))
            else { throw WorkflowError.edited }
        case .astra(let engine):
            let result = try await compareWithAstra(source, engine: engine, vault: vault, speakerLimit: speakerLimit,
                                                    enhanced: enhanced)
            merges = result.merges
            breakdown = result.breakdown
        }
        try Task.checkCancellation()
        guard !screenLocked, !dirty.contains(id), meeting(id) == note else { throw WorkflowError.edited }
        guard !merges.isEmpty else { return 0 }
        change(id) { $0.applySpeakerMerges(merges, breakdown: breakdown, savePrevious: savePrevious) }
        vectors[id] = nil
        answers[id] = nil
        answers[libraryChat] = nil
        guard !dirty.contains(id) else { throw WorkflowError.unsaved }
        return merges.count
    }

    /// Matching is independent of the selected cross-clip merge method. A
    /// missing voice sample must not prevent finishing the recap.
    func matchRemainingVoices(_ id: UUID, settings: Preferences) async throws {
        if var note = meeting(id), note.voiceContactIDs != nil, settings.workflow.file(for: note).separate {
            let original = note.speakers
            note.suggestParticipants()
            if note.speakers != original { change(id) { $0.speakers = note.speakers } }
        }
        guard settings.matchVoices, preferences.matchVoices, installed.contains(.speakers),
              let source = meeting(id), let vault, !source.matchingContacts(knownVoices).isEmpty else { return }
        let dual = settings.voiceReview && preferences.voiceReview && installed.contains(.turnReview)
        guard dual || source.hasRepeatedVoiceHints ||
            source.speakers.contains(where: { $0.needsName && $0.voiceSuggestion != true }) else { return }
        let contacts = knownVoices
        busy[id] = String(localized: "Matching saved voices locally")
        do {
            let result = try await FileTranscriber(voices: voices).reviewVoices(source, vault: vault, contacts: contacts,
                enhanced: settings.workflow.voicesEnhanced, dual: dual, refreshing: false,
                backend: settings.voiceBackend, progress: progress(id))
            try Task.checkCancellation()
            guard !screenLocked, contacts.sameEnrollments(as: knownVoices), preferences.matchVoices,
                  let current = meeting(id), current.speakers == source.speakers, current.utterances == source.utterances,
                  current.voiceContactIDs == source.voiceContactIDs, current.tracks == source.tracks,
                  current.recordingEdit == source.recordingEdit else { throw WorkflowError.edited }
            // A change to learned evidence invalidates only the pending
            // suggestions. Let the rest of this meeting's workflow finish.
            if contacts == knownVoices, !dual || (preferences.voiceReview && installed.contains(.turnReview)) {
                _ = try saveVoiceMatches(current, speakers: result.speakers, checks: result.checks, automatic: true,
                                         resolved: result.resolvedChecks, verifiedShorts: result.verifiedShorts)
            }
        } catch let error as WorkflowError { throw error }
        catch {
            try Task.checkCancellation()
            change(id) { $0.warn(error.localizedDescription) }
        }
    }

    func rematchVoices(_ id: UUID) {
        guard let note = meeting(id), let vault, !demo, !screenLocked, note.state != .recording,
              installed.contains(.speakers), preferences.matchVoices, !knownVoices.isEmpty else { return }
        guard !note.matchingContacts(knownVoices).isEmpty else {
            notify(String(localized: "Choose participants with saved voices first."))
            return
        }
        let contacts = knownVoices
        run(id, String(localized: "Matching saved voices locally")) { [self] in
            let dual = preferences.voiceReview && installed.contains(.turnReview)
            let result = try await FileTranscriber(voices: voices).reviewVoices(note, vault: vault, contacts: contacts,
                enhanced: preferences.workflow.voicesEnhanced, dual: dual, refreshing: true,
                backend: preferences.voiceBackend, progress: progress(id))
            try Task.checkCancellation()
            guard !screenLocked, preferences.matchVoices, installed.contains(.speakers),
                  contacts == knownVoices, let current = meeting(id), current.speakers == note.speakers,
                  current.utterances == note.utterances, current.tracks == note.tracks,
                  current.recordingEdit == note.recordingEdit, current.voiceContactIDs == note.voiceContactIDs,
                  current.voiceChecks == note.voiceChecks, dual == (preferences.voiceReview && installed.contains(.turnReview))
            else { throw WorkflowError.edited }
            let merged = try saveVoiceMatches(current, speakers: result.speakers, checks: result.checks, automatic: false,
                                              resolved: result.resolvedChecks, verifiedShorts: result.verifiedShorts)
            try await classifyBackgroundNoise(id, settings: preferences)
            let pendingCount = meeting(id)?.pendingVoiceChecks().count ?? 0
            if merged > 0 {
                notifyVoiceConsolidation(merged)
            } else if dual && result.profiles < 2 {
                notify(String(localized: "Refreshed locally. Confirm samples for two participants to review individual turns."))
            } else if dual && result.profiles < note.matchingContacts(contacts).count {
                notify(String(format: String(localized: "%@ voices available for review · %@ turns to check"),
                              "\(result.profiles)", "\(pendingCount)"))
            } else {
                notify(String(format: String(localized: "Refreshed · %@ name suggestions · %@ turns to review"),
                              "\(result.count)", "\(pendingCount)"))
            }
        }
    }

    /// Explicit refresh saves the state from before matching. An automatic
    /// workflow may already have saved a hand-edited transcript for undo.
    func saveVoiceMatches(_ source: Meeting, speakers: [Speaker], checks: [VoiceCheck],
                          automatic: Bool, includeLegacy: Bool = false, resolved: Set<UUID> = [],
                          verifiedShorts: Set<UUID>? = nil) throws -> Int {
        guard !screenLocked, meeting(source.id) == source else { throw WorkflowError.edited }
        // A group-only refresh cannot resolve a prior per-turn conflict.
        var pending = checks
        if let old = source.voiceChecks {
            let examined = Set(checks.map(\.id)).union(resolved)
            pending += old.filter { !examined.contains($0.id) }
        }
        func applyReview(_ note: inout Meeting) {
            note.speakers = speakers
            note.voiceChecks = pending.isEmpty ? nil : pending
            guard let verifiedShorts else { return }
            for i in note.utterances.indices {
                let line = note.utterances[i]
                if verifiedShorts.contains(line.id) {
                    note.utterances[i].shortAttribution = .verified
                } else if !automatic && line.shortAttribution == .verified {
                    note.utterances[i].shortAttribution = nil
                }
            }
        }
        var next = source
        applyReview(&next)
        let merges = next.voiceConsolidation(in: knownVoices, includeLegacy: includeLegacy,
                                              timelines: voiceSourceTimelines)
        if !merges.isEmpty || next.utterances != source.utterances {
            if !automatic || source.previousTranscript == nil {
                next = source
                next.saveBeforeRegroup()
                applyReview(&next)
            }
            next.consolidateVoices(merges, directory: knownVoices)
            try commitGrouping(next, replacing: source)
        } else if next != source {
            change(source.id) { $0 = next }
            guard !dirty.contains(source.id) else { throw WorkflowError.unsaved }
        }
        return merges.count
    }

    func consolidateExistingVoices(_ id: UUID) {
        guard !demo, !screenLocked, !voiceStorageError, busy[id] == nil,
              let source = meeting(id), source.state != .recording else { return }
        do {
            let count = try saveVoiceMatches(source, speakers: source.speakers, checks: source.voiceChecks ?? [],
                                             automatic: false, includeLegacy: true)
            if count > 0 { notifyVoiceConsolidation(count) }
            else { notify(String(localized: "No unambiguous voice matches to merge. Check namesakes and disputed turns.")) }
        } catch { report(error) }
    }

    private func notifyVoiceConsolidation(_ count: Int) {
        notify(String(format: String(localized: "Merged %@ duplicate speaker IDs. Undo in transcript."), count.formatted()))
    }
}
