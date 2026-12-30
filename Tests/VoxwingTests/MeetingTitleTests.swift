import FinchEngine
import Foundation
import Testing
@testable import Voxwing

@Suite(.serialized) @MainActor
struct MeetingTitleTests {
    @Test func selectedModelWindowFollowsTheModelAndEndpoint() throws {
        var prefs = Preferences()
        prefs.writer = .codex
        let model = ModelDescriptor(id: "test", name: "Test", supportsAudio: false, contextWindow: 96_000)
        prefs.endpoint.select(model)
        let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        #expect(try saved.configuration()?.contextWindow == 96_000)
        prefs.endpoint.enterModel("other", catalog: [model])
        #expect(prefs.endpoint.contextWindow == nil)
        prefs.endpoint.select(model)
        prefs.endpoint.baseURL = "https://example.com/v1"
        #expect(prefs.endpoint.contextWindow == nil)
    }

    @Test func freeformIsTheDefaultAndExistingStylesRoundTrip() throws {
        let note = Meeting(title: "Recording", origin: .imported)
        let prefs = Preferences()
        #expect(AnalysisChoice(prefs, for: note).template == .automatic)
        let original = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
        for (key, expected) in [("Let the model choose", NoteTemplate.automatic), ("Meeting", .general),
                                ("Project review", .project), ("Custom", .custom)] {
            var saved = original
            saved["template"] = key
            let recovered = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: saved))
            #expect(AnalysisChoice(recovered, for: note).template == expected)
            #expect(RecordingWorkflow(note, settings: recovered).settings.template == expected)
        }
    }

    @Test func legacyImportsAndExplicitChoices() throws {
        var prefs = Preferences()
        prefs.writer = .openAI
        var note = Meeting(title: "audio", origin: .imported)
        #expect(AnalysisChoice(prefs, for: note).useModelTitle)
        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
        payload["generateDefaultTitles"] = false
        prefs = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: payload))
        #expect(!AnalysisChoice(prefs, for: note).useModelTitle)
        prefs.titlePolicy = .defaults
        note.defaultTitle = false
        #expect(!AnalysisChoice(prefs, for: note).useModelTitle)
        prefs.titlePolicy = .always
        #expect(AnalysisChoice(prefs, for: note).useModelTitle)
        note.localOnly = true
        #expect(!AnalysisChoice(prefs, for: note).useModelTitle)
    }

    @Test func manualTitleIsSavedWithTheSummaryAndSearchIndex() async throws {
        let app = Workspace(demo: true)
        app.sessionGate = SessionGate(consoleReady: { true })
        app.bootstrap()
        defer { app.shutdown() }
        app.preferences.workflow.imported.summarize = true
        try app.importText("Ellis: I'll plant the acorns tomorrow.", title: "Orchard")
        let note = try #require(app.selected)
        var choice = AnalysisChoice(app.preferences, for: note)
        choice.writer = .extracts
        choice.title = "   Woodland project   "
        #expect(app.selected?.title == "Orchard")
        try await app.generateRecap(note.id, choice: choice, preferences: app.preferences)
        let saved = try #require(try app.vault?.load().meetings.first(where: { $0.id == note.id }))
        #expect(saved.title == "Woodland project")
        #expect(saved.utterances == note.utterances && saved.recap.items.count == note.recap.items.count)
        app.query = "Woodland"
        #expect(app.visible.map(\.id) == [note.id])
        app.change(note.id) { $0.restoreRecap() }
        #expect(app.meeting(note.id)?.title == "Orchard")
    }

    @Test func titleAndRecapUndoTogetherUntilASeparateEdit() throws {
        var note = Meeting(title: "recording", origin: .imported)
        note.defaultTitle = true
        note.recap = Recap(overview: "Old")
        var prefs = Preferences()
        prefs.writer = .codex
        #expect(prefs.titlePolicy == .defaults)
        let choice = AnalysisChoice(prefs, for: note)
        #expect(choice.useModelTitle)
        var result = Recap(overview: "New")
        result.proposedTitle = "发布评审"
        choice.apply(result, to: &note)
        #expect(note.title == "发布评审" && note.defaultTitle != true && note.recap.proposedTitle == nil)
        let exported = note.export(.json)
        #expect(exported.contains("发布评审") && !exported.contains("recording"))
        #expect(!exported.contains("previousRecapTitle") && !exported.contains("proposedTitle"))
        note = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(note))
        note.restoreRecap()
        #expect(note.title == "recording" && note.defaultTitle == true && note.recap.overview == "Old")
        note.restoreRecap()
        #expect(note.title == "发布评审" && note.recap.overview == "New")
        note.title = "Edited after saving"
        note.restoreRecap()
        #expect(note.title == "Edited after saving" && note.recap.overview == "Old")
    }

    @Test func customCalendarAndLegacyTitlesAreProtectedUnlessExplicitlySelected() throws {
        var prefs = Preferences()
        prefs.writer = .codex
        prefs.titlePolicy = .defaults
        prefs = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        var note = Meeting(title: "Keep", origin: .room)
        #expect(!AnalysisChoice(prefs, for: note).useModelTitle)
        note.defaultTitle = true
        note.calendarTitle = "Calendar"
        #expect(!AnalysisChoice(prefs, for: note).useModelTitle)
        note.calendarTitle = nil
        note.title = "Custom"
        var choice = AnalysisChoice(prefs, for: note)
        #expect(!choice.useModelTitle)
        choice.automaticTitle = true
        var recap = Recap(overview: "Updated")
        choice.apply(recap, to: &note)
        #expect(note.title == "Custom" && note.recap.overview == "Updated")
        recap.proposedTitle = "Model choice"
        choice.apply(recap, to: &note)
        #expect(note.title == "Model choice")
    }

    @Test func laterRenameWinsEvenIfTheModelReturnsAValidTitle() {
        var note = Meeting(title: "Original", origin: .imported)
        var choice = AnalysisChoice(Preferences(), for: note)
        choice.writer = .codex
        choice.automaticTitle = true
        var recap = Recap(overview: "New")
        recap.proposedTitle = "From model"
        note.title = "From details"
        choice.apply(recap, to: &note)
        #expect(note.title == "From details" && note.recap.overview == "New")
        choice.automaticTitle = false
        choice.title = "Outdated input"
        choice.apply(recap, to: &note)
        #expect(note.title == "From details")
    }

    @Test func transcriptUndoKeepsTheTitleHistoryButNeverRevertsNewEdits() {
        for edit in [true, false] {
            var note = Meeting(title: "Old title", origin: .room)
            note.recap = Recap(overview: "Old recap")
            note.replaceRecap(Recap(overview: "New recap"), renamingTo: "New title")
            note.prepareForNewTranscript()
            if edit { note.title = "Independent title" }
            note.restoreTranscript()
            note.restoreRecap()
            #expect(note.recap.overview == "Old recap")
            #expect(note.title == (edit ? "Independent title" : "Old title"))
        }
    }

    @Test func emptySummaryCannotCommitDraftTitle() async throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        let note = Meeting(title: "Keep", origin: .note)
        try #require(app.insert(note))
        var choice = AnalysisChoice(app.preferences, for: note)
        choice.writer = .extracts
        choice.title = "Should not apply"
        do {
            try await app.generateRecap(note.id, choice: choice, preferences: app.preferences)
            Issue.record("Empty meeting unexpectedly produced a summary")
        } catch IntelligenceFailure.noContent {}
        #expect(app.meeting(note.id)?.title == "Keep")
    }
}
