import FinchEngine
import Foundation

extension Workspace {
    /// Even when "always transcribe" is enabled, a derived meeting owns a curated transcript.
    /// Fill untranscribed pieces independently and persist each completed piece for retry.
    func processEditedRecording(_ source: Meeting, job: RecordingWorkflow,
                                engine: NotebookIntelligence? = nil, recapEngine: NotebookIntelligence? = nil,
                                recapWriter: Writer? = nil, comparisonEngine: NotebookIntelligence? = nil) async throws {
        guard let vault, let edit = source.recordingEdit else { throw WorkflowError.unavailable }
        var expected = source
        var options = job.settings
        if let recapWriter { options.writer = recapWriter }
        if job.transcribe {
            for (index, piece) in edit.pieces.enumerated() where piece.needsText {
                try Task.checkCancellation()
                guard !screenLocked, meeting(source.id) == expected, !dirty.contains(source.id) else { throw WorkflowError.edited }
                let slice = try transcriptionSlice(source, index: index)
                busy[source.id] = String(localized: "Transcribing missing audio")
                let draft: TranscriptDraft
                do {
                    draft = try await transcribePiece(slice, owner: source.id, index: index, vault: vault, engine: engine, job: job)
                } catch IntelligenceFailure.noContent {
                    try Task.checkCancellation()
                    guard meeting(source.id) == expected else { throw WorkflowError.edited }
                    change(source.id) { $0.warn(String(localized: "No speech recognized in one segment. Retry with Identify speakers.")) }
                    guard let updated = meeting(source.id) else { throw WorkflowError.edited }
                    expected = updated
                    continue
                }
                try Task.checkCancellation()
                guard !screenLocked, meeting(source.id) == expected else { throw WorkflowError.edited }
                guard !draft.utterances.isEmpty else { throw IntelligenceFailure.noContent }
                expected = try commitPiece(draft, slice: slice, source: expected, index: index)
            }
        }
        try await finishEditProcessing(source, expected: expected, job: job, options: options,
                                       engine: recapEngine ?? engine, comparisonEngine: comparisonEngine)
    }

    func transcriptionSlice(_ source: Meeting, index: Int) throws -> Meeting {
        guard let edit = source.recordingEdit, edit.pieces.indices.contains(index), edit.pieces[index].needsText
        else { throw WorkflowError.edited }
        var segment = edit.pieces[index]
        var slice = Meeting(title: "", origin: meeting(segment.source)?.origin ?? source.origin)
        slice.localOnly = source.localOnly
        slice.tracks = segment.tracks
        slice.duration = segment.duration
        slice.voiceContactIDs = source.voiceContactIDs
        slice.recordingEdit = edit
        segment.start = 0
        slice.recordingEdit?.pieces = [segment]
        return slice
    }

    @discardableResult
    func commitPiece(_ draft: TranscriptDraft, slice: Meeting, source: Meeting, index: Int) throws -> Meeting {
        guard let edit = source.recordingEdit, edit.pieces.indices.contains(index), edit.pieces[index].needsText,
              meeting(source.id) == source else { throw WorkflowError.edited }
        change(source.id) { result in
            result.appendTranscript(draft.applying(to: slice), at: edit.pieces[index].start)
            result.utterances.sort { $0.start < $1.start }
            result.recordingEdit?.pieces[index].needsText = false
            for warning in draft.warnings { result.warn(warning) }
            result.transcriptComplete = result.recordingEdit?.pieces.contains(where: \.needsText) == false && result.warnings.isEmpty
        }
        guard let updated = meeting(source.id), !dirty.contains(source.id) else { throw WorkflowError.unsaved }
        requestJournals[source.id]?.committed()
        return updated
    }

    private func transcribePiece(_ slice: Meeting, owner: UUID, index: Int, vault: NotebookVault, engine: NotebookIntelligence?,
                                 job: RecordingWorkflow) async throws -> TranscriptDraft {
        let options = job.settings
        if let engine {
            return try await engine.transcribe(slice, vault: vault, clipSize: Double(options.transcriptionSeconds),
                enhanced: options.workflow.transcriptionEnhanced, labelSpeakers: job.flow.separate,
                continuePairs: options.continuePairs, checkpointOwner: owner, pieceIndex: index, progress: progress(owner))
        }
        return try await localDraft(slice, preferences: options, cues: [])
    }

    private func finishEditProcessing(_ source: Meeting, expected: Meeting, job: RecordingWorkflow,
                                      options: Preferences, engine: NotebookIntelligence?,
                                      comparisonEngine: NotebookIntelligence?) async throws {
        try Task.checkCancellation()
        guard !screenLocked, meeting(source.id) == expected, !dirty.contains(source.id) else { throw WorkflowError.edited }
        guard !expected.utterances.isEmpty else { return }
        try await alignWorkflowSpeakers(expected, job: job, comparisonEngine: comparisonEngine)
        if job.identification, let latest = meeting(source.id) {
            try await recognize(latest, answers: [], show: true)
        } else { try await finishVoices(source.id, settings: options) }
        try Task.checkCancellation()
        if !job.identification, !job.comparisonOnly, try await checkBoundary(source.id, settings: options, engine: engine) { return }
        if job.summarize, preferences.workflow.file(for: source).summarize, let current = meeting(source.id) {
            busy[source.id] = String(localized: "Writing recap")
            var choice = AnalysisChoice(options, for: current)
            choice.automaticTitle = false
            try await generateRecap(source.id, choice: choice, preferences: options, engine: engine)
        }
        notifyWorkflowCompletion(job, for: expected)
    }

    func finishContinuation(_ live: LiveSession, parent: UUID) async throws {
        try await live.finishCaptions()
        try Task.checkCancellation()
        guard let next = meeting(live.id), !screenLocked, next.state == .ready else { throw WorkflowError.edited }
        var parts = [next]
        var previous: UUID? = parent
        var visited = Set([live.id])
        while let id = previous {
            guard let earlier = meeting(id), visited.insert(id).inserted else { throw WorkflowError.edited }
            parts.append(earlier)
            previous = earlier.continuationOf
        }
        let joined = try RecordingEdit.join(parts, title: next.title, fill: false)
        try saveRecordingEdit([joined], from: parts, running: live.id)
        // The original capture grant is scoped to that session. Respect the choice made
        // on the resume sheet, including local transcription with a model recap.
        let plan = live.delivering && !joined.localOnly ? live.plan : nil
        var settings = plan?.options ?? live.settings
        settings.workflow.liveEngine = .device
        settings.workflow.after.engine = .device
        if let plan, plan.mode == .after || plan.fullPass {
            settings.workflow.after.engine = plan.options.writer == .codex ? .codex :
                (plan.options.writer == .openAI ? .openAI : .device)
        }
        let job = RecordingWorkflow(joined, settings: settings)
        let audio = plan?.fullPass == true ? (plan?.refinementEngine ?? plan?.engine) : nil
        let references = plan?.refinementEngine == nil && audio != nil ? (plan?.references ?? []) : []
        if !references.isEmpty { referenceJobs.insert(joined.id) }
        run(joined.id, String(localized: "Running workflow")) { [self] in
            defer { referenceJobs.remove(joined.id) }
            try Task.checkCancellation()
            guard references.isEmpty || (preferences.matchVoices && references.allSatisfy(knownVoices.containsEnrollment))
            else { throw IntelligenceFailure.privacy }
            try await processEditedRecording(joined, job: job, engine: audio, recapEngine: plan?.engine,
                                              recapWriter: plan?.options.writer,
                                              comparisonEngine: plan?.compareAstra == true ? plan?.engine : nil)
        }
    }
}
