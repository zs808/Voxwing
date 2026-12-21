import CryptoKit
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct LibraryOrganizationTests {
    private func workspace() throws -> Workspace {
        let app = Workspace(demo: false)
        app.vault = try NotebookVault(directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                      key: SymmetricKey(size: .bits256))
        app.sessionGate = SessionGate(consoleReady: { true })
        app.preferences.writer = .openAI
        return app
    }

    @Test func onePassSavesTwoViewsAndUndoWithoutChangingMeetings() async throws {
        let app = try workspace()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var first = Meeting(title: "First", origin: .room)
        first.tags = ["Manual"]
        let second = Meeting(title: "Second", origin: .room, startedAt: first.startedAt.addingTimeInterval(60))
        let third = Meeting(title: "Third", origin: .room, startedAt: second.startedAt.addingTimeInterval(60))
        for note in [second,third,first] { try #require(app.insert(note)) }
        #expect(app.visible.map(\.id) == [third.id,second.id,first.id])
        let bytes = try app.meetings.map { try Data(contentsOf: vault.document($0.id)) }
        app.show(second.id, tab: .transcript)
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { _, _, _ in
            #"{"meetings":[{"id":1,"project":"A","kind":"sync"},{"id":2,"project":"B","kind":"technical"},{"id":3,"project":"A","kind":"technical"}]}"#
        }
        try await app.organize(app.visible, writer: .openAI, endpoint: app.preferences.endpoint, engine: engine)
        #expect(app.selectedID == second.id && app.tab == .transcript)
        #expect(app.organization.current.mode == .project)
        #expect(app.organization.groups(app.visible).map { $0.meetings.map(\.id) } == [[third.id,first.id],[second.id]])
        app.setGrouping(.kind)
        #expect(app.organization.groups(app.visible).map { $0.meetings.map(\.id) } == [[third.id],[second.id,first.id]])
        app.selectedTag = "Manual"
        #expect(app.organization.groups(app.visible).first?.meetings == [first])
        app.selectedTag = nil
        #expect(try vault.loadOrganization(LibraryOrganization.self) == app.organization)
        let data = try Data(contentsOf: vault.root.appending(path: "Organization.v1"))
        #expect(!String(decoding: data, as: UTF8.self).contains(first.id.uuidString))
        app.undoOrganization()
        #expect(app.organization == LibraryOrganization())
        #expect(try vault.loadOrganization(LibraryOrganization.self) == app.organization)
        #expect(try app.meetings.map { try Data(contentsOf: vault.document($0.id)) } == bytes)
    }

    @Test func manualEditsAndNewMeetingsSurviveRefreshAndUndo() throws {
        let a = Meeting(title: "A", origin: .room)
        let b = Meeting(title: "B", origin: .room)
        let c = Meeting(title: "C", origin: .room)
        var layout = LibraryOrganization()
        layout.apply([a.id:.init(project: "Alpha", kind: .customer)])
        layout.assign(.init(project: "Pinned", kind: .interview), to: a.id)
        layout.apply([a.id:.init(project: "Wrong", kind: .other), b.id:.init(project: "Beta", kind: .training)])
        #expect(layout.current.labels[a.id]?.project == "Pinned")
        #expect(layout.groups([a,b,c]).last?.meetings == [c])
        layout.undo()
        #expect(layout.current.labels[a.id]?.project == "Pinned" && layout.current.labels[b.id] == nil)
        layout.assign(nil, to: a.id)
        #expect(layout.current.mode == .date && layout.manual.isEmpty)
    }

    @Test func privateBusyAndHiddenMeetingsStayOutOfCloudRequests() throws {
        let app = try workspace()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var notes = (0..<7).map { Meeting(title: "Test \($0)", origin: .room) }
        notes[1].localOnly = true
        notes[2].archived = true
        notes[3].state = .recording
        notes[4].defaultTitle = true
        app.busy[notes[5].id] = "Busy"
        app.organization.assign(.init(project: "Personal", kind: .other), to: notes[6].id)
        app.meetings = notes
        #expect(app.organizationCandidates(app.visible, writer: .openAI) == [notes[0]])
        #expect(Set(app.organizationCandidates(app.visible, writer: .apple).map(\.id)) == [notes[0].id,notes[1].id])
    }

    @Test func staleRequestDoesNotReplaceExistingLayout() async throws {
        let app = try workspace()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let note = Meeting(title: "Original", origin: .room)
        try #require(app.insert(note))
        app.organization.apply([note.id:.init(project: "Saved", kind: .customer)])
        try app.saveOrganization(app.organization)
        let before = app.organization
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { _, _, _ in
            await MainActor.run { app.change(note.id) { $0.title = "Edited" } }
            return #"{"meetings":[{"id":1,"project":"Stale","kind":"planning"}]}"#
        }
        await #expect(throws: Workspace.WorkflowError.self) {
            try await app.organize([note], writer: .openAI, endpoint: app.preferences.endpoint, engine: engine)
        }
        #expect(app.organization == before)
        #expect(try vault.loadOrganization(LibraryOrganization.self) == before)
        app.destroy(.note(note.id))
        #expect(app.organization.current.labels.isEmpty && app.organization.previous?.labels.isEmpty == true)
    }

    @Test func editBetweenBatchesPreventsSendingTheNextBatch() async throws {
        let app = try workspace()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let first = Meeting(title: "First", origin: .room)
        let later = Meeting(title: "Outdated", origin: .room)
        app.meetings = [first,later]
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "test", contextWindow: 1800)) {
            _, input, _ in
            #expect(input.contains("First") && !input.contains("Outdated"))
            await MainActor.run { app.meetings[1].title = "Updated" }
            return #"{"meetings":[{"id":1,"project":"A","kind":"sync"}]}"#
        }
        await #expect(throws: Workspace.WorkflowError.self) {
            try await app.organize([first,later], writer: .openAI, endpoint: app.preferences.endpoint, engine: engine)
        }
        #expect(app.meetings[1].title == "Updated" && app.organization == LibraryOrganization())
    }

    @Test func lockedOrganizationDoesNotOverwriteSavedLabels() throws {
        let app = try workspace()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var layout = LibraryOrganization()
        layout.assign(.init(project: "Existing", kind: .planning), to: UUID())
        try app.saveOrganization(layout)
        app.organizationStorageError = true
        #expect(throws: Workspace.WorkflowError.self) { try app.saveOrganization(LibraryOrganization()) }
        #expect(try vault.loadOrganization(LibraryOrganization.self) == layout)
    }

    @Test func projectNamesWithDifferentCapitalizationShareOneSection() {
        let a = Meeting(title: "A", origin: .call)
        let b = Meeting(title: "B", origin: .call)
        var layout = LibraryOrganization()
        layout.assign(.init(project: "Billing", kind: .planning), to: a.id)
        layout.apply([b.id:.init(project: "billing", kind: .sync)])
        #expect(layout.groups([a,b]).count == 1)
        #expect(layout.projects.count == 1)
    }
}
