import FinchEngine
import Foundation

/// Scoped to a single press of Start. Neither this choice nor the permission
/// to deliver future audio is saved in Preferences.
enum CaptureMode: String, CaseIterable {
    case device = "On this Mac"
    case live = "Live model captions + recap"
    case after = "Send audio after recording + recap"
    case recap = "Local transcript + model recap"
}

struct CaptureChoice {
    var mode: CaptureMode = .device
    var writer: Writer = .codex
    var confirmed = false
    var refine = false
    var referenceIDs: Set<UUID> = []
    var resolveUnknown = true

    func plan(in settings: Preferences, localOnly: Bool, contacts: [KnownVoice] = []) throws -> CapturePlan? {
        guard mode != .device else { return nil }
        guard writer.isLocal || (!localOnly && confirmed) else { throw IntelligenceFailure.privacy }
        guard writer.supportsAudio else { throw ModelError.audioUnsupported }
        var options = settings
        options.writer = writer
        guard options.endpoint.model.nonEmpty != nil else { throw ModelError.missingModel }
        if mode != .recap && options.endpoint.transcriptionModel.nonEmpty == nil { throw ModelError.missingModel }
        if writer.editableEndpoint {
            try ModelConfiguration.validateEndpoint(options.endpoint.baseURL, local: writer.isLocal)
        }
        guard let config = try options.configuration() else { throw ModelError.missingModel }
        if (writer == .openAI || writer == .openRouter) && !config.hasKey { throw ModelError.invalidKey }
        let selected = contacts.filter { referenceIDs.contains($0.id) && $0.referenceMP3 != nil }
        guard referenceIDs.isEmpty || (selected.count == referenceIDs.count && selected.count <= 6 &&
            writer == .codex && config.model == "gpt-6.3-astra" && mode != .recap && options.matchVoices)
        else { throw IntelligenceFailure.privacy }
        let engine = NotebookIntelligence(config: config, uploadKbps: options.uploadKbps, references: selected)
        var plan = CapturePlan(mode: mode, options: options, engine: engine,
                               fullPass: mode == .after || mode == .live && refine)
        plan.references = selected
        plan.resolveUnknown = resolveUnknown && writer == .codex && config.model == "gpt-6.3-astra"
        return plan
    }
}

struct CapturePlan {
    let mode: CaptureMode
    let options: Preferences
    let engine: NotebookIntelligence
    let fullPass: Bool
    var references: [KnownVoice] = []
    var resolveUnknown = false

    var summary: RecapOptions {
        RecapOptions(mode: options.writer.isLocal ? .device : .transcript, template: options.template,
                     custom: options.instructions, language: options.language)
    }
}

extension Workspace {
    func beginCaptioning(_ live: LiveSession) {
        guard let plan = live.plan, let clips = live.clips, !demo else { return }
        live.captionTask = Task { [weak self, weak live] in
            do {
                for try await clip in clips.stream {
                    try Task.checkCancellation()
                    guard let self, let live, let meeting = self.meeting(live.id),
                          live.delivering, !self.screenLocked else { throw CancellationError() }
                    let lines = try await plan.engine.captionTurns(clip, for: meeting)
                    try Task.checkCancellation()
                    guard live.delivering, !self.screenLocked else { throw CancellationError() }
                    self.acceptTurns(lines, source: clip.source, in: live, references: plan.references)
                }
            } catch {
                guard let self, let live, live.delivering, !Task.isCancelled else { return }
                self.stopDelivery(live, reason: error is CancellationError ? String(localized: "Captioning paused for privacy.") : error.localizedDescription)
            }
        }
    }

    func stopDelivery(_ live: LiveSession, reason: String = "") {
        guard live.delivering else { return }
        live.revoke()
        change(live.id) { note in
            note.transcriptComplete = false
            note.warn([reason, String(localized: "Provider processing stopped. Audio stays saved here. Use Transcribe to finish later.")]
                .filter { !$0.isEmpty }.joined(separator: " "))
        }
    }

    /// The recorder and file handles have already closed. Finish the last live
    /// clips inside the same cancellable job as the transcript and recap.
    func finishCapture(_ live: LiveSession) async throws {
        let id = live.id
        guard let plan = live.plan else {
            try await finishLocally(id, cues: live.cues, settings: live.settings)
            return
        }
        if let captionTask = live.captionTask {
            try await withTaskCancellationHandler {
                await captionTask.value
                try Task.checkCancellation()
            } onCancel: { captionTask.cancel() }
        }
        guard live.delivering, !screenLocked, !demo, let note = meeting(id), let vault else { return }
        try Task.checkCancellation()
        if plan.fullPass {
            let preview = plan.engine.supportsTranscriptPreview ? startPreview(note, names: plan.references.map(\.name)) : nil
            let draft = try await plan.engine.transcribe(note, vault: vault, clipSize: Double(plan.options.audioClipSeconds),
                                                         preview: preview, progress: progress(id))
            let unresolved = draft.speakers.contains { $0.needsName && $0.voiceSuggestion != true }
            let refined = try await refineModelDraft(note, draft: draft, settings: plan.options, cues: live.cues,
                separate: unresolved && plan.resolveUnknown ? true : nil)
            try Task.checkCancellation()
            guard meeting(id)?.utterances == note.utterances, meeting(id)?.speakers == note.speakers else {
                throw WorkflowError.edited
            }
            updateTranscript(id, refined)
        } else if plan.mode == .recap {
            try await completeLocalTranscript(id, cues: live.cues, options: plan.options)
        } else if !note.utterances.isEmpty {
            // Reuse the timed text. Resolve cross-clip identity locally only when needed.
            let needsAnalysis = live.unresolved && plan.resolveUnknown
            let skipAnalysis = !live.unresolved && !plan.references.isEmpty
            let refined = try await refineModelDraft(note, settings: plan.options, cues: live.cues,
                separate: needsAnalysis ? true : (skipAnalysis ? false : nil))
            try Task.checkCancellation()
            guard meeting(id)?.utterances == note.utterances, meeting(id)?.speakers == note.speakers else {
                throw WorkflowError.edited
            }
            // Short clips may skip quiet passages. Only a full pass qualifies
            // for "after successful transcription" audio removal.
            updateTranscript(id, refined, complete: false)
        }
        try Task.checkCancellation()
        guard live.delivering, !screenLocked, let current = meeting(id) else { return }
        guard !current.utterances.isEmpty else { throw IntelligenceFailure.noContent }
        if current.recap.isEmpty { change(id) { $0.recap = LocalExtract.recap(for: current) } }
        guard let prepared = meeting(id) else { return }
        let recap = try await plan.engine.summarize(prepared, options: plan.summary, progress: progress(id))
        try Task.checkCancellation()
        guard !recap.isEmpty else { throw IntelligenceFailure.noContent }
        guard let result = meeting(id), result.recap == prepared.recap, result.speakers == prepared.speakers,
              result.utterances == prepared.utterances else { throw WorkflowError.edited }
        change(id) { $0.replaceRecap(recap) }
        try cleanupAfterSuccess(id)
    }

    func refineModelDraft(_ note: Meeting, draft: TranscriptDraft? = nil, settings: Preferences, cues: [SpeakerCue],
                          separate: Bool? = nil) async throws -> TranscriptDraft {
        guard let vault else { throw WorkflowError.unavailable }
        var result = try await FileTranscriber(voices: voices).refine(
            draft?.applying(to: note) ?? note, vault: vault, separateSpeakers: separate ?? (settings.speakerSeparation && preferences.speakerSeparation),
            profiles: settings.matchVoices && preferences.matchVoices ? knownVoices : [], cues: cues,
            removeEcho: settings.removeEcho, wordTracks: draft?.wordTracks ?? [], progress: progress(note.id))
        result.warnings += draft?.warnings ?? []
        return result
    }
}
