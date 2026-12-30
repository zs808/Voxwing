import FinchEngine
import Foundation

/// A single immutable plan drives the button label and the job. A manual run
/// reuses saved text unless full transcription was explicitly selected.
struct RecordingWorkflow: Equatable {
    let settings: Preferences
    let flow: FileWorkflow
    let provider: WorkflowEngine
    let transcribe: Bool
    let summarize: Bool
    let replace: Bool
    let automatic: Bool
    let identification: Bool

    init(_ note: Meeting, settings source: Preferences, automatic: Bool = false, identification: Bool = false,
         merge: (hasText: Bool, missing: Bool, local: Bool, candidates: Int)? = nil) {
        self.automatic = automatic
        self.identification = identification
        var flow = source.workflow.file(for: note)
        if identification {
            flow.summarize = false
            flow.merge = .off
            flow.separate = true
        }
        let imported = note.origin == .imported
        let hasTextSteps = flow.transcribe != .off || (!imported && source.liveCaptions)
        // Never use an old provider or voice options hidden by the transcription switch.
        if !hasTextSteps {
            flow.engine = .device
            flow.separate = false
            flow.summarize = imported && flow.summarize
        }
        let configured = imported ? flow.engine : source.afterEngine
        self.flow = flow
        let missing = merge?.missing ?? note.recordingEdit?.pieces.contains(where: \.needsText)
        transcribe = flow.transcribe != .off && (missing ?? (note.utterances.isEmpty || flow.transcribe == .always))
        replace = missing == nil && transcribe && (!note.utterances.isEmpty || !note.recap.isEmpty)
        summarize = flow.summarize && (transcribe || (merge?.hasText ?? !note.utterances.isEmpty))
        let compare = flow.canMerge && flow.merge == .astra &&
            (merge?.candidates ?? note.speakers.count(where: \.canAlignByVoice)) > 1
        provider = (merge?.local ?? note.localOnly) || !(transcribe || summarize || compare) ? .device : configured
        var options = source.forWorkflow(flow)
        options.writer = provider.writer ?? (source.writer.isLocal ? source.writer : .extracts)
        settings = options
    }

    /// A lightweight preview avoids copying the full transcript on each keystroke.
    static func mergePreview(_ ordered: [Meeting], settings: Preferences) -> Self? {
        guard let first = ordered.first else { return nil }
        let hasText = ordered.contains { !$0.utterances.isEmpty }
        let missing = ordered.contains(where: \.needsRecordingText)
        let candidates = ordered.reduce(0) { $0 + $1.speakers.count(where: \.canAlignByVoice) }
        return Self(first, settings: settings, merge: (hasText, missing, ordered.contains(where: \.localOnly), candidates))
    }

    var label: String {
        provider == .device ? String(localized: "Run workflow")
            : String(format: String(localized: "Run workflow · %@"), provider.title)
    }

    var comparisonOnly: Bool { provider != .device && !transcribe && !summarize }

    func missedLocalMerge(for note: Meeting, installed: Bool) -> Bool {
        !installed && flow.canMerge && (flow.merge == .local || flow.merge == .automatic)
            && note.speakers.count(where: \.canAlignByVoice) > 1
    }

    var help: String {
        if provider == .device { return String(localized: "Run the configured steps on this Mac.") }
        if comparisonOnly {
            return String(format: String(localized: "Reuse the transcript. Send only short voice clips to %@ to merge speakers. Usage charges may apply."), provider.title)
        }
        if transcribe {
            return String(format: String(localized: "Send audio and any enabled speaker clips or summary text to %@. Usage charges may apply."), provider.title)
        }
        return String(format: String(localized: "Reuse the transcript. Send enabled summary text or speaker clips to %@. Usage charges may apply."), provider.title)
    }

    func makeEngine() throws -> NotebookIntelligence? {
        guard let writer = provider.writer else { return nil }
        let choice = CaptureChoice(mode: transcribe ? .after : .recap, writer: writer, confirmed: true)
        return try choice.plan(in: settings, localOnly: false)?.engine
    }
}

extension Workspace {
    func notifyWorkflowCompletion(_ job: RecordingWorkflow, for note: Meeting) {
        if job.missedLocalMerge(for: note, installed: installed.contains(.speakers)) {
            notify(String(localized: "Speaker merge skipped. Install speaker recognition in Settings."), icon: "info.circle.fill")
        } else {
            notify(String(localized: "Workflow complete"))
        }
    }

    func canProcessAutomaticCall(_ live: LiveSession, app: String) -> Bool {
        guard !demo, !screenLocked, !settingsPending, !dirty.contains(live.id),
              !live.automaticProcessingCancelled, live.plan == nil,
              live.automaticAppID == app, preferences.permitsAutomaticWorkflow(for: app, startedWith: live.settings),
              let note = meeting(live.id), note.origin == .call, !note.localOnly, note.state == .ready,
              !note.tracks.isEmpty, note.recap.isEmpty, !note.utterances.contains(where: \.edited)
        else { return false }
        return true
    }

    func runWorkflow(_ note: Meeting, job: RecordingWorkflow) {
        let id = note.id
        guard !screenLocked, !demo, session?.id != id, note.state != .recording, !note.tracks.isEmpty else { return }
        guard meeting(id) == note, job == RecordingWorkflow(note, settings: preferences, identification: job.identification) else {
            report(WorkflowError.edited)
            return
        }
        guard job.transcribe || job.summarize || job.flow.measuresAudio || job.flow.shouldArchive(seconds: note.duration)
                || !note.utterances.isEmpty && (job.flow.canMerge || job.settings.matchVoices || job.settings.detectsNoise(for: note)) else {
            sheet = .settings(.workflow)
            return
        }
        run(id, String(localized: "Running workflow")) { [self] in
            try validateWorkflowSource(note)
            if selectedID == id { player.close() }
            try await prepareTracks(id, settings: job.settings)
            try await compressTracks(id, settings: job.settings)
            try validateWorkflowSource(note)
            guard let prepared = meeting(id) else { throw WorkflowError.unavailable }
            try await processRecording(prepared, job: job)
        }
    }

    private func validateWorkflowSource(_ source: Meeting) throws {
        try Task.checkCancellation()
        guard !dirty.contains(source.id) else { throw WorkflowError.unsaved }
        guard !screenLocked, !demo, let current = meeting(source.id), current.localOnly == source.localOnly,
              current.tracks == source.tracks, current.state == source.state, current.recap == source.recap,
              current.utterances == source.utterances, current.speakers == source.speakers
        else { throw WorkflowError.edited }
    }

    /// Both entry points arrive here after preparing the tracks. Save the transcript
    /// before secondary requests, keeping the pre-run revision through speaker changes.
    func processRecording(_ source: Meeting, job: RecordingWorkflow, cues: [SpeakerCue] = [],
                          engine injected: NotebookIntelligence? = nil) async throws {
        try validateWorkflowSource(source)
        let id = source.id
        guard let vault, !source.tracks.isEmpty, source.state != .recording else { throw IntelligenceFailure.noAudio }
        guard job.provider == .device || !source.localOnly else { throw IntelligenceFailure.privacy }
        let options = job.settings
        let flow = job.flow
        let engine = try job.provider == .device ? nil : (injected ?? job.makeEngine())
        if source.recordingEdit != nil {
            try await processEditedRecording(source, job: job, engine: engine, comparisonEngine: engine)
            return
        }
        let contacts = knownVoices
        let matching = options.matchVoices && preferences.matchVoices && installed.contains(.speakers) && !contacts.isEmpty
        var raw: TranscriptDraft?
        var matched = false
        if job.transcribe {
            busy[id] = String(localized: "Preparing transcript")
            let draft: TranscriptDraft
            if let engine {
                draft = try await engine.transcribe(source, vault: vault, clipSize: Double(options.transcriptionSeconds),
                    enhanced: options.workflow.transcriptionEnhanced, labelSpeakers: flow.separate,
                    continuePairs: options.continuePairs,
                    preview: engine.supportsTranscriptPreview ? startPreview(source, labels: flow.separate) : nil,
                    progress: progress(id))
                raw = draft
            } else {
                draft = try await localDraft(source, preferences: options, cues: cues)
                matched = matching && options.speakerSeparation
            }
            try validateWorkflowSource(source)
            guard !draft.utterances.isEmpty else { throw IntelligenceFailure.noContent }
            guard !matched || (contacts.sameEnrollments(as: knownVoices) && preferences.matchVoices) else { throw WorkflowError.edited }
            updateTranscript(id, draft, replacing: job.replace, complete: false, createExcerpt: false)
            guard !dirty.contains(id) else { throw WorkflowError.unsaved }
        }

        guard let note = meeting(id), !note.utterances.isEmpty else {
            notify(String(localized: "Audio processing complete"))
            return
        }
        let cluster = flow.clusterLocally(note.speakers, installed: installed.contains(.speakers),
                                          separate: options.speakerSeparation)
        if flow.canMerge && flow.merge == .astra, engine != nil, note.speakers.count > 1 {
            try await alignWorkflowSpeakers(note, job: job, comparisonEngine: engine)
        } else if (raw != nil || job.automatic) && (cluster || options.removeEcho || raw?.wordTracks.isEmpty == false) {
            let draft = try await refineModelDraft(note, draft: raw, settings: options, cues: cues, separate: cluster)
            try validateWorkflowSource(note)
            matched = cluster && matching
            guard !matched || (contacts.sameEnrollments(as: knownVoices) && preferences.matchVoices) else { throw WorkflowError.edited }
            let changed = draft.utterances != note.utterances || draft.speakers != note.speakers
            updateTranscript(id, draft, complete: false, savePrevious: changed && !job.replace)
        } else if !job.transcribe, cluster {
            try await alignWorkflowSpeakers(note, job: job, comparisonEngine: nil)
        }
        guard !dirty.contains(id) else { throw WorkflowError.unsaved }
        if job.identification, let latest = meeting(id) {
            try await recognize(latest, answers: [], show: true)
        } else { try await finishVoices(id, settings: options) }
        if job.transcribe {
            change(id) { $0.transcriptComplete = $0.warnings.isEmpty && !$0.utterances.isEmpty }
        }
        if !job.identification, !job.comparisonOnly, try await checkBoundary(id, settings: options, engine: engine) { return }
        if job.summarize, preferences.workflow.file(for: source).summarize, let prepared = meeting(id) {
            try validateWorkflowSource(prepared)
            busy[id] = String(localized: "Writing recap")
            let choice = AnalysisChoice(options, for: prepared)
            try await generateRecap(id, choice: choice, preferences: options, engine: engine)
        }
        try Task.checkCancellation()
        if job.transcribe { try cleanupAfterSuccess(id) }
        if !dirty.contains(id) { notifyWorkflowCompletion(job, for: note) }
    }
}
