import FinchEngine
import Foundation
import Testing
@testable import Voxwing

@Suite @MainActor
struct CapturePlanTests {
    @Test func aBlankDedicatedSpeechModelCannotSilentlyUseTheChatEndpoint() {
        var settings = Preferences()
        settings.writer = .compatible
        settings.endpoint.model = "recap"
        settings.endpoint.baseURL = "https://provider.test/v1"
        settings.endpoint.speech = SpeechAPI(model: " ")
        let choice = CaptureChoice(mode: .live, writer: .compatible, confirmed: true)
        #expect(throws: ModelError.missingModel) { _ = try choice.plan(in: settings, localOnly: false) }
    }

    @Test func aDefaultOrAutomaticStartCanNeverSendToCloud() throws {
        var setup = Preferences()
        setup.writer = .codex
        let basic = CaptureChoice()
        #expect(try basic.plan(in: setup, localOnly: false) == nil)
        for mode in [CaptureMode.live, .after, .recap] {
            var choice = CaptureChoice(mode: mode, writer: .codex)
            #expect(throws: IntelligenceFailure.privacy) { _ = try choice.plan(in: setup, localOnly: false) }
            choice.confirmed = true
            #expect(throws: IntelligenceFailure.privacy) { _ = try choice.plan(in: setup, localOnly: true) }
            let plan = try #require(try choice.plan(in: setup, localOnly: false))
            #expect(plan.options.writer == .codex)
            #expect(plan.fullPass == (mode == .after))
            #expect((plan.mode == .live) == (mode == .live))
            #expect(plan.summary.mode == .transcript && !plan.summary.includeNotes)
            setup.writer = .extracts
            #expect(plan.options.writer == .codex)
        }
    }

    @Test func optionalLocalProcessingUsesOnlyAnExistingServerAndModel() throws {
        var settings = Preferences()
        settings.writer = .ollama
        let choice = CaptureChoice(mode: .live, writer: .ollama, refine: true)
        #expect(throws: ModelError.missingModel) { _ = try choice.plan(in: settings, localOnly: true) }
        settings.endpoint.model = "already-installed"
        let plan = try #require(try choice.plan(in: settings, localOnly: true))
        #expect(plan.fullPass && plan.options.writer == .ollama)
        #expect(plan.summary.mode == .device)
        settings.endpoint.baseURL = "https://example.com/v1"
        #expect(throws: ModelError.invalidLocalEndpoint) { _ = try choice.plan(in: settings, localOnly: true) }
    }

    @Test func revokingDeliveryStopsAQueuedRequestAndDoesNotStopTheRecorder() async throws {
        let app = Workspace(demo: true)
        app.bootstrap()
        defer { app.shutdown() }
        var note = Meeting(title: "Private", origin: .call)
        note.state = .recording
        try #require(app.insert(note))
        let choice = CaptureChoice(mode: .live, writer: .codex, confirmed: true)
        let plan = try #require(try choice.plan(in: Preferences(), localOnly: false))
        let live = LiveSession(id: note.id, app: nil, microphone: true, room: false, plan: plan)
        live.phase = .recording
        app.session = live
        let task = Task { try? await Task.sleep(for: .seconds(30)) }
        live.captionTask = Task { await withTaskCancellationHandler { _ = await task.value } onCancel: { task.cancel() } }
        app.setPrivacy(note.id, local: true, share: false)
        #expect(!live.delivering)
        #expect(live.captionTask?.isCancelled == true)
        #expect(app.session === live && live.phase == .recording)
        await live.captionTask?.value
        #expect(task.isCancelled)
        #expect(app.meeting(note.id)?.localOnly == true)
        app.setPrivacy(note.id, local: false, share: false)
        #expect(!live.delivering)
    }
}

extension CapturePlanTests {
    @Test func codexClipChoicesPersistWithoutAffectingOtherProviders() throws {
        var options = Preferences()
        options.writer = .codex
        options.audioClipSeconds = 120
        #expect(options.transcriptionSeconds == 120 && !options.continuePairs)
        options.transcriptionSeconds = 900
        options.continuePairs = true
        options.writer = .openAI
        #expect(options.transcriptionSeconds == 120 && !options.continuePairs)
        var restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(options))
        restored.writer = .codex
        #expect(restored.transcriptionSeconds == 900 && restored.continuePairs)
        #expect(try restored.configuration()?.timeout == 1200)
        restored.workflow.imported.compress = .off
        #expect(restored.forWorkflow(restored.workflow.imported).transcriptionSeconds == 900)
        #expect(restored.forWorkflow(restored.workflow.after).transcriptionSeconds == 900)
        #expect(restored.forWorkflow(restored.workflow.imported).uploadKbps == nil)
    }

    @Test func automaticDefaultsAndExplicitDurationsSurviveRelaunch() throws {
        var settings = Preferences()
        for writer in Writer.allCases where writer.supportsAudio {
            settings.writer = writer
            #expect(settings.transcriptionSeconds == 0)
            settings.transcriptionSeconds = writer == .openAI ? 1200 : 300
        }
        var restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(settings))
        for writer in Writer.allCases where writer.supportsAudio {
            restored.writer = writer
            #expect(restored.transcriptionSeconds == (writer == .openAI ? 1200 : 300))
        }
        restored.writer = .openAI
        restored.endpoint.api = .chatCompletions
        #expect(restored.endpoint.api == .responses)
        restored.transcriptionSeconds = 0
        #expect(restored.transcriptionSeconds == 0)
    }

    @Test func migratingOldOpenAISettingsRetainsModelCapabilities() throws {
        var old = Preferences()
        old.writer = .openAI
        old.endpoints[Writer.openAI.rawValue] = Endpoint(model: "recap", api: .chatCompletions, supportsAudio: false,
                                                       contextWindow: 8192, maxOutputTokens: 4096)
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(old))
        #expect(restored.endpoint.api == .responses && !restored.endpoint.canTranscribe)
        #expect(restored.endpoint.contextWindow == 8192 && restored.endpoint.maxOutputTokens == 4096)
    }

    @Test func compressionDefaultsAndRouting() throws {
        var legacy = Preferences()
        legacy.writer = .codex
        legacy.audioClipSeconds = 120
        var settings = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(legacy))
        #expect(settings.audioClipSeconds == 120)
        #expect(settings.compressAudio && !settings.keepOriginal)
        #expect(settings.uploadKbps == 32)
        settings.compressionKbps = 48
        settings.keepOriginal = true
        let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(settings))
        #expect(saved.keepOriginal && saved.uploadKbps == 48)
        settings.writer = .ollama
        #expect(settings.uploadKbps == nil)
        settings.writer = .codex
        settings.compressAudio = false
        #expect(settings.uploadKbps == nil)
    }
}
