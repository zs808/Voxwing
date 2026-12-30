import AppKit
import FinchEngine
import UniformTypeIdentifiers

extension Workspace {
    // Originals are not rewritten. If either half is missing (e.g. a crash during save)
    // the parent automatically reappears in Recent.
    var foldedRecordings: Set<UUID> {
        let groups = Dictionary(grouping: meetings.compactMap(\.recordingEdit).filter { !$0.undone }, by: \.group)
        var result = Set<UUID>()
        for group in groups.values {
            if let edit = group.first, edit.parents.count > 1 || group.count == 2 {
                result.formUnion(edit.parents)
            }
        }
        return result
    }

    func isRecordingSource(_ id: UUID) -> Bool {
        meetings.contains { note in
            if note.continuationOf == id && (note.state == .recording || note.state == .interrupted || jobs[note.id] != nil) {
                return true
            }
            guard let edit = note.recordingEdit else { return false }
            return edit.parents.contains(id) || edit.pieces.contains { $0.source == id }
        }
    }

    var recentInterruption: Meeting? {
        guard preferences.workflow.promptToResume, session == nil, !demo else { return nil }
        let folded = foldedRecordings
        return meetings.first {
            $0.state == .interrupted && ($0.origin == .room || $0.origin == .call) &&
                !$0.archived && !$0.tracks.isEmpty && !folded.contains($0.id) &&
                Date.now.timeIntervalSince($0.startedAt) - $0.duration < 24 * 3600
        }
    }

    func offerContinuation(_ note: Meeting) {
        guard session == nil, !screenLocked, meeting(note.id) != nil else { return }
        pendingApp = applications.first { $0.id == note.captureAppID || $0.name == note.appName }
        pendingCalendar = nil
        panels.dismissPrompt()
        sheet = .resume(note.id)
    }

    func saveRecordingEdit(_ notes: [Meeting], from parents: [Meeting], running: UUID? = nil) throws {
        guard !screenLocked, !demo, let vault, let first = notes.first, let edit = first.recordingEdit,
              Set(edit.parents) == Set(parents.map(\.id)),
              parents.allSatisfy({ meeting($0.id) == $0 && ($0.id == running || jobs[$0.id] == nil) }),
              notes.allSatisfy({ meeting($0.id) == nil && $0.recordingEdit?.group == edit.group })
        else { throw WorkflowError.edited }
        for parent in parents {
            if autosaves[parent.id] != nil || dirty.contains(parent.id) {
                guard persist(parent.id) else { throw WorkflowError.unsaved }
            }
        }
        for piece in notes.flatMap({ $0.recordingEdit?.pieces ?? [] }) {
            for track in piece.tracks where !FileManager.default.fileExists(atPath: vault.audio(track, for: piece.source).path) {
                throw AudioFiles.Failure.noTrack
            }
        }
        do {
            for note in notes { try vault.save(note) }
        } catch {
            for note in notes { try? vault.erase(note.id) }
            throw error
        }
        for note in notes { try? index?.update(note) }
        meetings.insert(contentsOf: notes, at: 0)
        if parents.contains(where: { $0.id == player.meetingID }) { player.close() }
        if running == nil || parents.contains(where: { $0.id == selectedID }) {
            filter = .recent
            selectedTag = nil
            query = ""
            show(first.id)
        }
    }

    func undoRecordingEdit(_ note: Meeting) {
        guard let edit = note.recordingEdit, !edit.undone, let parent = edit.parents.first else { return }
        let siblings = meetings.filter { $0.recordingEdit?.group == edit.group }
        guard siblings.allSatisfy({ jobs[$0.id] == nil && !foldedRecordings.contains($0.id) }) else {
            notify(String(localized: "Finish or undo later edits first."))
            return
        }
        for result in siblings {
            change(result.id) { copy in
                copy.recordingEdit?.undone = true
                copy.archived = true
            }
        }
        if siblings.contains(where: { $0.id == player.meetingID }) { player.close() }
        filter = meeting(parent)?.archived == true ? .archive : .recent
        show(parent)
        notify(String(localized: "Originals restored. Edited copies are in Archive."))
    }

    func joinRecordings(_ parents: [Meeting], title: String, fill: Bool, process: Bool, preview: RecordingWorkflow?) {
        do {
            let result = try RecordingEdit.join(parents, title: title, fill: fill)
            let job = RecordingWorkflow(result, settings: preferences)
            guard !process || job == preview else { throw WorkflowError.edited }
            try saveRecordingEdit([result], from: parents)
            sheet = nil
            if process { runWorkflow(result, job: job) }
        } catch { report(error) }
    }

    func splitRecording(_ note: Meeting, at cut: Double, first: String, second: String, summarize: Bool, discussion: Bool) {
        do {
            let parts = try RecordingEdit.split(note, at: cut, first: first, second: second)
            try saveRecordingEdit(parts, from: [note])
            sheet = nil
            let options = RecordingWorkflow(note, settings: preferences).settings
            if summarize { recapPart(parts[0], options: options) }
            if discussion { recapPart(parts[1], options: options) }
        } catch { report(error) }
    }

    private func recapPart(_ note: Meeting, options: Preferences, engine: NotebookIntelligence? = nil,
                           automatic: Bool = false) {
        guard !note.recapSource.utterances.isEmpty else { return }
        if automatic { automaticWorkflowJobs.insert(note.id) }
        run(note.id, String(localized: "Writing recap")) { [self] in
            defer { if automatic { automaticWorkflowJobs.remove(note.id) } }
            try Task.checkCancellation()
            guard let current = meeting(note.id), current.utterances == note.utterances, current.speakers == note.speakers,
                  current.recap == note.recap, current.localOnly == note.localOnly, !screenLocked else { throw WorkflowError.edited }
            var choice = AnalysisChoice(options, for: note)
            choice.automaticTitle = false
            try await generateRecap(note.id, choice: choice, preferences: options, engine: engine)
        }
    }

    func splitWriter(_ note: Meeting) -> Writer {
        let configured = RecordingWorkflow(note, settings: preferences).settings.writer
        if configured == .extracts && !note.localOnly { return preferences.writer }
        return configured
    }

    func suggestSplit(_ note: Meeting) {
        var options = RecordingWorkflow(note, settings: preferences).settings
        options.writer = splitWriter(note)
        run(note.id, String(localized: "Finding the end of the meeting")) { [self] in
            guard let config = try options.configuration() else { throw ModelError.missingModel }
            let suggestion = try await NotebookIntelligence(config: config).recordingBoundary(note)
            try Task.checkCancellation()
            guard !screenLocked, meeting(note.id) == note else { throw WorkflowError.edited }
            change(note.id) { $0.splitSuggestion = suggestion }
            if suggestion == nil { notify(String(localized: "No clear ending found. Pick a point manually.")) }
        }
    }

    /// Called after speaker matching and before the normal summary. Analysis failure must
    /// never prevent a recap. One split per pass, with no recursion into the new meetings.
    func checkBoundary(_ id: UUID, settings: Preferences, engine: NotebookIntelligence?) async throws -> Bool {
        let policy = settings.workflow.splitMode
        guard policy != .off, let note = meeting(id), note.state == .ready, !note.tracks.isEmpty,
              !demo, !screenLocked, note.utterances.count >= 4, note.duration >= 60 else { return false }
        let suggestion: SplitSuggestion?
        do {
            let writer: NotebookIntelligence
            if let engine { writer = engine }
            else if settings.writer.isLocal, let config = try settings.configuration() {
                writer = NotebookIntelligence(config: config)
            } else { return false }
            busy[id] = String(localized: "Finding the end of the meeting")
            suggestion = try await writer.recordingBoundary(note)
        } catch {
            try Task.checkCancellation()
            notify(String(localized: "Couldn’t check for a split. Continuing with the full recording."))
            return false
        }
        try Task.checkCancellation()
        guard !screenLocked, let latest = meeting(id), latest.localOnly == note.localOnly,
              latest.utterances == note.utterances, latest.speakers == note.speakers else { throw WorkflowError.edited }
        guard let suggestion, let line = note.utterances.first(where: { $0.id == suggestion.line }) else {
            if note.splitSuggestion != nil { change(id) { $0.splitSuggestion = nil } }
            return false
        }
        guard policy == .automatic, preferences.workflow.splitMode == .automatic, suggestion.automatic else {
            change(id) { $0.splitSuggestion = suggestion }
            return false
        }
        let parts = try RecordingEdit.split(latest, at: line.start, first: suggestion.first, second: suggestion.second)
        try saveRecordingEdit(parts, from: [latest], running: id)
        if settings.workflow.file(for: note).summarize && preferences.workflow.file(for: note).summarize {
            let automatic = automaticWorkflowJobs.contains(id)
            recapPart(parts[0], options: settings, engine: engine, automatic: automatic)
            if settings.workflow.summarizeDiscussion && preferences.workflow.summarizeDiscussion {
                recapPart(parts[1], options: settings, engine: engine, automatic: automatic)
            }
        }
        return true
    }

    func exportRecording(_ note: Meeting) {
        guard let vault else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = note.title + ".wav"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(note.id, String(localized: "Exporting audio")) {
            try await AudioFiles.exportRecording(note, vault: vault, to: url)
        }
    }
}
