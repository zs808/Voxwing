import CryptoKit
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct RecapTemplatesTests {
    @Test func failedCommitKeepsLiveSettingsAndAllowsRetry() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: directory) }
        app.sessionGate = SessionGate(consoleReady: { true })
        let old = app.preferences
        var draft = old.recapTemplates
        draft.preferred = .builtIn(.interview)
        draft.edit(.builtIn(.interview), text: "New instructions")
        #expect(throws: Workspace.WorkflowError.self) { try app.saveTemplates(draft) }
        #expect(app.preferences == old)
        let vault = try NotebookVault(directory: directory, key: SymmetricKey(size: .bits256))
        app.vault = vault
        try app.saveTemplates(draft)
        #expect(app.preferences.template == .interview)
        #expect(try Preferences.read(from: vault).recapTemplates.prompt(.builtIn(.interview)) == "New instructions")
    }

    @Test func oldCustomTextAndAllStylesSurviveEditsAndRestart() throws {
        var settings = Preferences()
        settings.template = .custom
        settings.instructions = "Original instructions"
        let old = try JSONEncoder().encode(settings)
        #expect(!String(decoding: old, as: UTF8.self).contains("templateStorage"))
        var copy = try JSONDecoder().decode(Preferences.self, from: old)
        var library = copy.recapTemplates
        #expect(library.preferred == .builtIn(.custom))
        #expect(library.prompt(.builtIn(.custom)) == "Original instructions")
        #expect(RecapTemplates.builtIns.count == 10)
        let style = RecapTemplates.ID.builtIn(.general)
        library.edit(style, text: "Meeting focus")
        let personal = library.add(copying: style)
        #expect(library.prompt(personal) == "Meeting focus")
        library.rename(personal, to: " Release ")
        library.edit(personal, text: "Check release dependencies")
        library.preferred = personal
        #expect(copy.templateStorage == nil)
        copy.language = "中文"
        copy.recapTemplates = library
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = try NotebookVault(directory: directory, key: SymmetricKey(size: .bits256))
        try copy.save(to: vault)
        var restored = try Preferences.read(from: vault)
        #expect(restored.language == "中文")
        #expect(restored.recapTemplates.name(personal) == "Release")
        #expect(restored.recapTemplates.prompt(style) == "Meeting focus")
        #expect(restored.recapTemplates.preferred == personal)
        #expect(restored.instructions == "Original instructions")
        restored.recapTemplates.restore(style)
        #expect(restored.recapTemplates.prompt(style) == NoteTemplate.general.focus)
        #expect(!restored.recapTemplates.isModified(style))
        restored.recapTemplates.remove(personal)
        #expect(restored.recapTemplates.preferred == .builtIn(.automatic))
        #expect(restored.recapTemplates.personal.isEmpty)
        #expect(restored.instructions == "Original instructions")
    }

    @Test func newCustomTemplatesHaveDistinctNamesAndCannotReplaceBuiltIns() {
        var library = Preferences().recapTemplates
        let id = library.add()
        let next = library.add()
        #expect(library.name(id) != library.name(next))
        #expect(library.issue(id) != nil)
        library.edit(id, text: "Milestones and sign-off")
        #expect(library.issue(id) == nil)
        library.rename(id, to: "  " + library.name(.builtIn(.project)))
        #expect(library.issue(id) != nil)
        library.rename(id, to: "   ")
        #expect(library.issue(id) != nil)
        library.remove(.builtIn(.automatic))
        #expect(library.personal.count == 2)
    }

    @Test func manualAndAutomaticPathsUseOnlyTheChosenPrompt() async throws {
        var settings = Preferences()
        settings.writer = .openAI
        settings.instructions = "Other private instructions"
        var library = settings.recapTemplates
        library.edit(.builtIn(.general), text: "Team review prompt")
        let id = library.add()
        library.edit(id, text: "Personal release prompt")
        library.preferred = id
        settings.recapTemplates = library
        let note = try TextImport.parse("Sam: Review this.", title: "Example", extension: "txt")
        let automatic = RecordingWorkflow(note, settings: settings).settings.recapOptions(mode: .transcript)
        var manual = AnalysisChoice(settings, for: note)
        #expect(manual.templateID == id)
        manual.templateID = .builtIn(.general)
        let once = settings.recapOptions(mode: manual.mode, selection: manual.templateID)
        #expect(settings.recapTemplates.preferred == id)
        let plan = CapturePlan(mode: .after, options: settings,
                               engine: NotebookIntelligence(config: .init(provider: .openAI, model: "test")),
                               fullPass: true)
        for (choice, expected) in [(automatic, "Personal release prompt"), (plan.summary, "Personal release prompt"),
                                   (once, "Team review prompt")] {
            let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { prompt, _, _ in
                #expect(prompt.contains(expected))
                #expect(!prompt.contains("Other private instructions"))
                #expect(!prompt.contains(expected == "Team review prompt" ? "Personal release prompt" : "Team review prompt"))
                #expect(prompt.contains("decision, action, question, topic, risk"))
                #expect(prompt.contains("@[[pN]]"))
                return #"{"overview":"Review","items":[]}"#
            }
            _ = try await engine.summarize(note, options: choice)
        }
    }
}
