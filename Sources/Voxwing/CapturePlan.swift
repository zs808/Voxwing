import FinchEngine
import Foundation

/// Scoped to a single press of Start. Neither this choice nor the permission
/// to deliver future audio is saved in Preferences.
enum CaptureMode: String, CaseIterable {
    case device = "On this Mac"
    case live = "Transcribe in batches while recording + recap"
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
    var compareAstra = false

    func hasModelLabels(in workflow: ProcessingWorkflow) -> Bool {
        mode == .after || mode == .live && (workflow.liveLabels || refine && workflow.after.transcribe != .off)
    }

    func plan(in settings: Preferences, localOnly: Bool, contacts: [KnownVoice] = []) throws -> CapturePlan? {
        guard mode != .device else { return nil }
        guard writer.isLocal || (!localOnly && confirmed) else { throw IntelligenceFailure.privacy }
        guard writer.supportsAudio else { throw ModelError.audioUnsupported }
        var options = mode == .live ? settings.forWorkflow(settings.workflow.after) : settings
        options.writer = writer
        guard options.endpoint.model.nonEmpty != nil else { throw ModelError.missingModel }
        if mode != .recap && options.endpoint.transcriptionModel.nonEmpty == nil { throw ModelError.missingModel }
        if mode != .recap && !options.endpoint.canTranscribe { throw ModelError.audioUnsupported }
        if writer.editableEndpoint {
            try ModelConfiguration.validateEndpoint(options.endpoint.baseURL, local: writer.isLocal)
        }
        guard let config = try options.configuration() else { throw ModelError.missingModel }
        if (writer == .openAI || writer == .openRouter) && !config.hasKey { throw ModelError.invalidKey }
        let selected = contacts.filter { referenceIDs.contains($0.id) && $0.referenceMP3 != nil }
        let allowReferences = mode == .live
            ? settings.matchVoices && settings.workflow.liveLabels && settings.workflow.liveReferences
            : options.matchVoices
        guard referenceIDs.isEmpty || (selected.count == referenceIDs.count && selected.count <= 6 &&
            config.supportsVoiceReferences && mode != .recap && allowReferences)
        else { throw IntelligenceFailure.privacy }
        let engine = NotebookIntelligence(config: config, uploadKbps: options.uploadKbps, references: selected)
        var plan = CapturePlan(mode: mode, options: options, engine: engine,
                               fullPass: mode == .after || mode == .live && refine)
        plan.references = selected
        if mode == .live && !options.matchVoices && !selected.isEmpty {
            plan.refinementEngine = NotebookIntelligence(config: config, uploadKbps: options.uploadKbps)
        }
        if compareAstra {
            guard hasModelLabels(in: options.workflow), options.endpoint.acceptsAudio,
                  writer == .codex || writer == .openAI,
                  options.workflow.after.canMerge, options.workflow.after.merge == .astra
            else { throw IntelligenceFailure.privacy }
            plan.compareAstra = true
        }
        plan.resolveUnknown = resolveUnknown && config.supportsVoiceReferences
        return plan
    }
}

struct CapturePlan {
    let mode: CaptureMode
    let options: Preferences
    let engine: NotebookIntelligence
    let fullPass: Bool
    var references: [KnownVoice] = []
    // A live reference grant is scoped to captioning if matching is off after recording.
    var refinementEngine: NotebookIntelligence?
    var resolveUnknown = false
    var compareAstra = false

    static func intervalLabel(_ windows: [AudioSource: Double]) -> String {
        func duration(_ seconds: Double) -> String {
            if seconds == 60 { return String(localized: "1 minute") }
            if seconds.truncatingRemainder(dividingBy: 60) == 0 {
                return String(format: String(localized: "%@ minutes"), "\(Int(seconds / 60))")
            }
            if seconds < 60 { return String(format: String(localized: "%@ seconds"), "\(Int(seconds))") }
            return ClockText.time(seconds)
        }
        if let first = windows.values.first, windows.values.allSatisfy({ $0 == first }) {
            return duration(first)
        }
        return AudioSource.allCases.compactMap { source in
            windows[source].map { NSLocalizedString(source.rawValue, comment: "") + " " + duration($0) }
        }.joined(separator: " · ")
    }

    func liveWindows(room: Bool, microphone: Bool) async -> [AudioSource: Double] {
        guard mode == .live else { return [:] }
        var result = [AudioSource: Double]()
        if microphone {
            result[.microphone] = await engine.liveClipSeconds(requested: options.transcriptionSeconds, mine: !room)
        }
        if !room {
            result[.system] = await engine.liveClipSeconds(requested: options.transcriptionSeconds, mine: false)
        }
        return result
    }

    var summary: RecapOptions {
        options.recapOptions(mode: options.writer.isLocal ? .device : .transcript)
    }
}

extension Workspace {
    func beginCaptioning(_ live: LiveSession) {
        guard let plan = live.plan, let clips = live.clips, !demo, let vault else { return }
        let journal = RequestJournal(vault: vault, id: live.id)
        live.journal = journal
        // Each source keeps its own order. Slow system audio must not block
        // delivery of the microphone window that ended at the same time.
        let consume: @MainActor @Sendable (AsyncThrowingStream<RecordedClip, Error>?) async -> Void = { [weak self, weak live] stream in
            guard let stream else { return }
            do {
                for try await clip in stream {
                    try Task.checkCancellation()
                    try clips.beginDelivery(clip)
                    guard let self, let live, let meeting = self.meeting(live.id),
                          live.delivering, !self.screenLocked else { throw CancellationError() }
                    try await plan.engine.transcribeLive(clip, for: meeting, requested: plan.options.transcriptionSeconds) { lines in
                        try await MainActor.run {
                            try Task.checkCancellation()
                            guard live.delivering, !self.screenLocked else { throw CancellationError() }
                            self.acceptTurns(lines, source: clip.source, in: live, references: plan.references)
                        }
                    }
                }
            } catch {
                guard let self, let live, live.delivering, !Task.isCancelled else { return }
                self.stopDelivery(live, reason: error is CancellationError ? String(localized: "Captioning paused for privacy.") : error.localizedDescription)
            }
        }
        live.captionTask = Task {
            await ModelRequest.$observe.withValue({ journal.record($0) }) {
                async let microphone: Void = consume(clips.microphoneStream)
                await consume(clips.stream)
                await microphone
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
    func finishCapture(_ live: LiveSession, workflowEngine: NotebookIntelligence? = nil) async throws {
        let id = live.id
        guard let plan = live.plan else {
            if let app = live.automaticAppID, live.settings.automaticEngine != .device {
                if canProcessAutomaticCall(live, app: app), let note = meeting(id) {
                    automaticWorkflowJobs.insert(id)
                    defer { automaticWorkflowJobs.remove(id) }
                    let job = RecordingWorkflow(note, settings: live.settings, automatic: true)
                    try await processRecording(note, job: job, cues: live.cues, engine: workflowEngine)
                    return
                }
                if !live.automaticProcessingCancelled && !screenLocked && meeting(id)?.localOnly == false &&
                    !preferences.automaticCloudEnabled {
                    notify(String(localized: "Processed locally. Enable automatic calls in Workflow → After recording to use the provider."))
                }
            }
            try await finishLocally(id, cues: live.cues, settings: live.settings)
            return
        }
        try await live.finishCaptions()
        guard live.delivering, !screenLocked, !demo, let note = meeting(id), let vault else { return }
        try Task.checkCancellation()
        let flow = plan.options.workflow.after
        if plan.fullPass && flow.transcribe != .off {
            let engine = plan.refinementEngine ?? plan.engine
            let names = plan.refinementEngine == nil ? plan.references.map(\.name) : []
            let preview = engine.supportsTranscriptPreview
                ? startPreview(note, names: names, labels: flow.separate) : nil
            let draft = try await engine.transcribe(note, vault: vault, clipSize: Double(plan.options.transcriptionSeconds),
                                                         enhanced: plan.options.workflow.transcriptionEnhanced,
                                                         labelSpeakers: flow.separate,
                                                         continuePairs: plan.options.continuePairs,
                                                         preview: preview, progress: progress(id))
            try Task.checkCancellation()
            guard live.delivering, !screenLocked, meeting(id)?.utterances == note.utterances,
                  meeting(id)?.speakers == note.speakers, meeting(id)?.recap == note.recap, note.recap.isEmpty,
                  !note.utterances.contains(where: \.edited) else {
                throw WorkflowError.edited
            }
            updateTranscript(id, draft, complete: false, savePrevious: !note.utterances.isEmpty)
            try await finishSpeakers(live, plan: plan, draft: draft, preserveLiveDraft: !note.utterances.isEmpty)
        } else if plan.mode == .recap {
            try await completeLocalTranscript(id, cues: live.cues, options: plan.options)
        } else if !note.utterances.isEmpty {
            try await finishSpeakers(live, plan: plan, draft: nil)
        }
        try Task.checkCancellation()
        if live.delivering {
            try await matchRemainingVoices(id, settings: plan.options)
            try await classifyBackgroundNoise(id, settings: plan.options)
        }
        guard live.delivering, !screenLocked, let current = meeting(id) else { return }
        if try await checkBoundary(id, settings: plan.options, engine: plan.engine) { return }
        guard flow.summarize, preferences.workflow.after.summarize, current.recap.isEmpty else {
            try cleanupAfterSuccess(id)
            return
        }
        guard !current.utterances.isEmpty else { throw IntelligenceFailure.noContent }
        if current.recap.isEmpty { change(id) { $0.recap = LocalExtract.recap(for: current) } }
        guard let prepared = meeting(id) else { return }
        let choice = AnalysisChoice(plan.options, for: prepared)
        var options = plan.summary
        options.generateTitle = choice.useModelTitle
        let recap = try await plan.engine.summarize(prepared, options: options, progress: progress(id))
        try Task.checkCancellation()
        guard !recap.isEmpty else { throw IntelligenceFailure.noContent }
        guard let result = meeting(id), result.recap == prepared.recap, result.speakers == prepared.speakers,
              result.utterances == prepared.utterances else { throw WorkflowError.edited }
        change(id) { choice.apply(recap, to: &$0) }
        try cleanupAfterSuccess(id)
    }

    private func finishSpeakers(_ live: LiveSession, plan: CapturePlan, draft: TranscriptDraft?,
                                preserveLiveDraft: Bool = false) async throws {
        let id = live.id
        guard live.delivering, !screenLocked, let note = meeting(id), let vault,
              note.recap.isEmpty, !note.utterances.contains(where: \.edited) else { throw WorkflowError.edited }
        let flow = plan.options.workflow.after
        let local = flow.clusterLocally(note.speakers, installed: installed.contains(.speakers),
                                        separate: plan.options.speakerSeparation || plan.resolveUnknown,
                                        unresolved: draft == nil && live.unresolved)
        if plan.compareAstra && flow.canMerge && note.speakers.count > 1 {
            let result = try await compareWithAstra(note, engine: plan.engine, vault: vault,
                                                     enhanced: plan.options.workflow.voicesEnhanced)
            try Task.checkCancellation()
            guard live.delivering, !screenLocked, meeting(id)?.utterances == note.utterances,
                  meeting(id)?.speakers == note.speakers, meeting(id)?.recap == note.recap else { throw WorkflowError.edited }
            change(id) {
                $0.applySpeakerMerges(result.merges, breakdown: result.breakdown, savePrevious: !preserveLiveDraft)
                $0.transcriptComplete = draft != nil && $0.warnings.isEmpty && !$0.utterances.isEmpty
            }
            vectors[id] = nil
        } else if local || plan.options.removeEcho || draft?.wordTracks.isEmpty == false {
            let contacts = knownVoices
            let refined = try await refineModelDraft(note, draft: draft, settings: plan.options, cues: live.cues, separate: local)
            try Task.checkCancellation()
            guard live.delivering, !screenLocked, meeting(id)?.utterances == note.utterances,
                  meeting(id)?.speakers == note.speakers, meeting(id)?.recap == note.recap,
                  !local || !plan.options.matchVoices || (preferences.matchVoices && knownVoices.sameEnrollments(as: contacts))
            else { throw WorkflowError.edited }
            let changed = refined.utterances != note.utterances || refined.speakers != note.speakers
            updateTranscript(id, refined, complete: draft != nil, savePrevious: changed && !preserveLiveDraft)
        } else {
            // Live text alone never qualifies for automatic source deletion.
            change(id) { record in
                if draft == nil {
                    let order = record.utterances.reduce(into: [String: Int]()) { index, line in
                        if index[line.speaker] == nil { index[line.speaker] = index.count }
                    }
                    record.speakers.sort { order[$0.id, default: .max] < order[$1.id, default: .max] }
                }
                record.transcriptComplete = draft != nil && record.warnings.isEmpty && !record.utterances.isEmpty
            }
        }
    }

    func refineModelDraft(_ note: Meeting, draft: TranscriptDraft? = nil, settings: Preferences, cues: [SpeakerCue],
                          separate: Bool? = nil) async throws -> TranscriptDraft {
        guard let vault else { throw WorkflowError.unavailable }
        var result = try await FileTranscriber(voices: voices).refine(
            draft?.applying(to: note) ?? note, vault: vault, separateSpeakers: separate ?? (settings.speakerSeparation && preferences.speakerSeparation),
            profiles: settings.matchVoices && preferences.matchVoices ? knownVoices : [], cues: cues,
            removeEcho: settings.removeEcho, wordTracks: draft?.wordTracks ?? [],
            enhancedVoices: settings.workflow.voicesEnhanced, progress: progress(note.id))
        result.warnings += draft?.warnings ?? []
        return result
    }
}
