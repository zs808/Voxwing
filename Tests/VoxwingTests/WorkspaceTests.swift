import FinchEngine
import Foundation
import Testing
@testable import Voxwing

@Suite(.serialized) @MainActor
struct WorkspaceTests {
    @Test func sharingAllIsTemporaryAndPreservesIndividualChoices() {
        let app = Workspace(demo: false)
        app.sessionGate = SessionGate(consoleReady: { true })
        var chosen = Meeting(title: "Chosen", origin: .room)
        chosen.shareWithAgents = true
        var archived = Meeting(title: "Archived", origin: .imported)
        archived.archived = true
        var hidden = Meeting(title: "Private", origin: .call)
        hidden.localOnly = true
        var live = Meeting(title: "Live", origin: .call)
        live.state = .recording
        app.meetings = [chosen, archived, hidden, live]
        #expect(app.agentMeetings().isEmpty)
        app.preferences.agentAccess = true
        #expect(app.agentMeetings() == [chosen])
        app.shareAllMeetings = true
        #expect(app.agentMeetings().map(\.id) == [chosen.id, archived.id])
        #expect(app.agentMeetings().allSatisfy { $0.agentReadable })
        #expect(app.meetings == [chosen, archived, hidden, live])
        app.meetings[3].state = .ready
        let added = Meeting(title: "New", origin: .imported)
        app.meetings.append(added)
        #expect(app.agentMeetings().map(\.id) == [chosen.id, archived.id, live.id, added.id])
        app.sessionGate = SessionGate(consoleReady: { false })
        #expect(app.agentMeetings().isEmpty)
        app.sessionGate = SessionGate(consoleReady: { true })
        app.shareAllMeetings = false
        #expect(app.agentMeetings() == [chosen])
        app.shareAllMeetings = true
        app.preferences.agentAccess = false
        #expect(!app.shareAllMeetings && app.agentMeetings().isEmpty)
        app.preferences.agentAccess = true
        #expect(app.agentMeetings() == [chosen])
    }

    @Test func recentNamesAreManualChoicesAndRespectPrivateMeetings() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        var target = Meeting(title: "Review", origin: .room)
        target.invitees = ["Invitee"]
        var past = Meeting(title: "Earlier", origin: .call)
        past.addSpeaker(name: "Lee")
        past.addSpeaker(name: "Invitee")
        past.addSpeaker(name: "Myself", isMe: true)
        var hidden = Meeting(title: "Secret", origin: .call)
        hidden.addSpeaker(name: "Hidden")
        hidden.localOnly = true
        try #require(app.insert(past) && app.insert(hidden) && app.insert(target))
        #expect(app.nameOptions(for: target) == ["Invitee", "Lee"])
        app.destroy(.note(past.id))
        #expect(app.nameOptions(for: target) == ["Invitee"])
    }

    @Test func anExactVoiceSampleCannotCompeteWithItself() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        let sample = [Float](repeating: 0.125, count: 256)
        try app.enroll(name: "Taylor", vector: sample)
        try app.enroll(name: "Taylor", vector: sample)
        #expect(app.knownVoices.count == 1)
        #expect(try app.vault?.loadVoices().count == 1)
    }

    @Test func aPastedTranscriptIsSearchableAndSavedWithoutAI() throws {
        let app = Workspace(demo: true)
        app.sessionGate = SessionGate(consoleReady: { true })
        app.bootstrap()
        defer { app.shutdown() }
        app.preferences.workflow.imported.summarize = true
        try app.importText("Ellis: I'll plant the acorns tomorrow.", title: "Orchard")
        let note = try #require(app.selected)
        #expect(note.speakers.first?.label == "Ellis")
        #expect(note.openActions.count == 1)
        #expect(note.recap.generatedBy == "Local excerpts")
        app.query = "acorn"
        #expect(app.visible.map(\.id) == [note.id])
        app.change(note.id) { $0.rename("p1", to: "Chloé"); $0.tags = ["Outdoor work"] }
        app.query = "chloe outdoor"
        #expect(app.visible.map(\.id) == [note.id])
        let library = try #require(try app.vault?.load())
        #expect(library.meetings.first?.export(.markdown).contains("Chloé") == true)
        app.destroy(.note(note.id))
        #expect(try app.vault?.load().meetings.isEmpty == true)
        #expect(app.visible.isEmpty)
    }

    @Test func cancellationAndMakingAMeetingPrivatePreserveEdits() async throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        let note = try #require(app.selected)
        app.run(note.id, "Writing") {
            try await Task.sleep(for: .seconds(30))
            Issue.record("Job continued after cancellation")
        }
        let job = try #require(app.jobs[note.id])
        app.run(app.libraryChat, "Asking") { try await Task.sleep(for: .seconds(30)) }
        let chat = try #require(app.jobs[app.libraryChat])
        app.change(note.id, delayed: true) { $0.notes += "\nCorrection" }
        app.setPrivacy(note.id, local: true, share: true)
        #expect(chat.isCancelled && job.isCancelled)
        await job.value
        await chat.value
        #expect(app.jobs.isEmpty)
        let saved = try #require(try app.vault?.load().meetings.first)
        #expect(saved.localOnly && !saved.agentReadable && !saved.shareWithAgents)
        #expect(saved.notes.hasSuffix("Correction"))
    }

    @Test func clearingWarningsCannotMarkAPartialRecordingAsComplete() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        let note = try #require(app.selected)
        let vault = try #require(app.vault)
        app.change(note.id) { $0.tracks = [.system]; $0.warn("Recording interrupted") }
        let url = vault.audio(.system, for: note.id)
        try Data([0, 0, 1, 0]).write(to: url)
        app.preferences.lifetime = .onTranscript
        app.change(note.id) { $0.warnings = [] }
        app.applyRetention()
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func replacementCannotRestoreAnOldRecapOntoDifferentPeople() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        let note = try #require(app.selected)
        let draft = try TextImport.parse("Nia: I will send the contract today.", title: "Second", extension: "txt")
        app.change(note.id) {
            $0.speakers = draft.speakers
            $0.utterances = draft.utterances
            $0.replaceRecap(LocalExtract.recap(for: draft))
            $0.restoreRecap()
        }
        let changed = try #require(app.selected)
        for action in changed.openActions {
            if let owner = action.owner { #expect(changed.speaker(owner) != nil) }
            if action.citation != nil { #expect(changed.citation(action) != nil) }
        }
    }

    @Test func undoPairsTheTranscriptSpeakersAndSummaryAndDoesNotExportHistory() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        let note = try #require(app.selected)
        app.change(note.id) {
            $0.prepareForNewTranscript()
            $0.speakers = []
            $0.utterances = []
            $0.recap.overview = "New overview"
            $0.notes = "An edit after transcription"
        }
        let saved = try #require(try app.vault?.load().meetings.first)
        #expect(!saved.export(.json).contains("rota"))
        app.restoreTranscript(note.id)
        let restored = try #require(app.selected)
        #expect(restored.speakers == note.speakers)
        #expect(restored.utterances == note.utterances)
        #expect(restored.recap == note.recap)
        #expect(restored.notes == "An edit after transcription")
        app.restoreTranscript(note.id)
        #expect(app.selected?.recap.overview == "New overview")
    }

    @Test func liveAskCannotTakeTheJobSlotNeededForFinalization() throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        var note = try #require(app.selected)
        note.state = .recording
        app.change(note.id) { $0.state = .recording }
        app.ask("Maya", id: note.id, about: [note], with: .extracts, notes: false)
        #expect(app.jobs[note.id] == nil)
    }
}
