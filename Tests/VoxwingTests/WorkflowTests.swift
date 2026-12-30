import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite
struct WorkflowTests {
    @Test func sharedPolicyRoundTripsWithSeparateTriggers() throws {
        var original = Preferences()
        original.compressAudio = false
        original.liveCaptions = false
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var prefs = try decoder.decode(Preferences.self, from: encoder.encode(original))
        #expect(prefs.processingWorkflow == nil)
        #expect(prefs.workflow.imported.compress == .off && !prefs.workflow.after.summarize)
        prefs.workflow.shared.compress = .automatic
        prefs.workflow.shared.summarize = true
        prefs.workflow.shared.engine = .codex
        prefs.workflow.shared.enhance = .off
        let restored = try decoder.decode(Preferences.self, from: encoder.encode(prefs))
        #expect(restored.workflow == prefs.workflow)
        #expect(!restored.liveCaptions && restored.workflow.after.compress == .automatic)
        #expect(restored.workflow.after.summarize && restored.workflow.imported.summarize)
        #expect(!restored.workflow.imported.shouldArchive(seconds: 29.99))
        #expect(restored.workflow.imported.shouldArchive(seconds: 30))
        #expect(restored.workflow.imported.enhance == .off)
        #expect(restored.workflow.playbackEnhanced && restored.workflow.transcriptionEnhanced && !restored.workflow.voicesEnhanced)
        #expect(try CaptureChoice().plan(in: restored, localOnly: false) == nil)
    }

    @Test func audioCatalogFollowsTheActualModelAndEndpoint() throws {
        var endpoint = Endpoint()
        let list = [ModelDescriptor(id: "other-audio", name: "Other", supportsAudio: true),
                    ModelDescriptor(id: "other-text", name: "Text", supportsAudio: false)]
        endpoint.enterModel("other-text", catalog: list)
        #expect(!endpoint.canTranscribe && !endpoint.acceptsAudio)
        endpoint.speech = SpeechAPI(model: "speech")
        #expect(endpoint.canTranscribe && !endpoint.acceptsAudio)
        endpoint.speech = nil
        endpoint.enterModel("other-audio", catalog: list)
        #expect(endpoint.supportsAudio == true)
        endpoint.api = .responses
        #expect(endpoint.supportsAudio == nil)
        endpoint.select(list[1])
        endpoint.baseURL = "https://example.invalid"
        #expect(endpoint.supportsAudio == nil)
        endpoint.select(list[1])
        endpoint.enterModel("not-in-catalog", catalog: list)
        #expect(endpoint.supportsAudio == nil && endpoint.canTranscribe)
        endpoint.select(list[0])
        let restored = try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(endpoint))
        #expect(restored == endpoint && restored.supportsAudio == true)
    }

    @Test func liveImportAndManualAlignmentUseTheConfiguredModel() throws {
        var prefs = Preferences()
        prefs.writer = .codex
        prefs.endpoint = Endpoint(model: "another-model", supportsAudio: true)
        let live = CaptureChoice(mode: .live, writer: .codex, confirmed: true)
        let upload = ImportChoice(source: .codex, confirmed: true)
        let merge = SpeakerMergeChoice(method: .astra, confirmed: true)
        let plan = try #require(try upload.plan(in: prefs, contacts: []))
        #expect(plan.primary.engine.config.model == "another-model")
        #expect(plan.recap.config.model == "another-model")
        #expect(try live.plan(in: prefs, localOnly: false)?.engine.config.model == "another-model")
        guard case .astra(let engine) = try merge.plan(in: prefs, localOnly: false, speakersInstalled: false) else {
            Issue.record("Expected only the configured audio model")
            return
        }
        #expect(engine.config.model == "another-model")
        #expect(throws: IntelligenceFailure.privacy) { try live.plan(in: prefs, localOnly: true) }
        prefs.endpoint.supportsAudio = false
        #expect(throws: ModelError.audioUnsupported) { try upload.plan(in: prefs, contacts: []) }
        #expect(throws: ModelError.audioUnsupported) { try merge.plan(in: prefs, localOnly: false, speakersInstalled: true) }
        #expect(throws: ModelError.audioUnsupported) { try live.plan(in: prefs, localOnly: false) }
    }

    @Test func oldStagesMigrateWithoutRestoringHiddenOptions() throws {
        let encoder = JSONEncoder()
        var recorded = try #require(JSONSerialization.jsonObject(with: encoder.encode(FileWorkflow())) as? [String: Any])
        recorded["match"] = true
        recorded["separate"] = true
        recorded["merge"] = "astra"
        recorded["engine"] = "codex"
        recorded["summarize"] = true
        var imported = recorded
        imported["match"] = false
        imported["summarize"] = false
        imported["engine"] = "openAI"
        let data = try JSONSerialization.data(withJSONObject: ["after": recorded, "imported": imported])
        let flow = try JSONDecoder().decode(ProcessingWorkflow.self, from: data)
        #expect(flow.after.canMatch && !flow.imported.canMatch)
        #expect(flow.shared.engine == .codex && !flow.shared.summarize)
        let saved = try encoder.encode(flow)
        #expect(try JSONDecoder().decode(ProcessingWorkflow.self, from: saved) == flow)
        let keys = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(keys["after"] == nil && keys["imported"] == nil && keys["shared"] != nil)
        #expect(!String(decoding: saved, as: UTF8.self).contains("astra"))
    }

    @Test func liveReferencesDoNotGrantAccessAfterRecording() throws {
        var prefs = Preferences()
        prefs.matchVoices = true
        var contact = KnownVoice(name: "Sample", vector: [0.1])
        contact.referenceMP3 = Data([0])
        let choice = CaptureChoice(mode: .live, writer: .codex, confirmed: true, referenceIDs: [contact.id])
        let plan = try #require(try choice.plan(in: prefs, localOnly: false, contacts: [contact]))
        #expect(plan.engine.references.count == 1)
        #expect(!plan.fullPass)
        prefs.workflow.recognizeAfter = false
        #expect(throws: IntelligenceFailure.privacy) { try choice.plan(in: prefs, localOnly: false, contacts: [contact]) }
    }

    @Test func automaticAlignmentPreservesTheOriginalLiveRevision() {
        var note = Meeting(title: "Test", origin: .room)
        let first = note.addSpeaker()
        note.utterances = [Utterance(speaker: first, start: 0, end: 1, text: "Live", track: .microphone)]
        let live = note.utterances
        note.saveTranscriptRevision()
        let second = note.addSpeaker()
        note.utterances = [Utterance(speaker: second, start: 0, end: 1, text: "Refined", track: .microphone)]
        note.applySpeakerMerges([second: first], savePrevious: false)
        #expect(note.speakers.count == 1 && note.utterances[0].speaker == first)
        note.restoreTranscript()
        #expect(note.utterances == live)
        note.restoreTranscript()
        #expect(note.utterances[0].text == "Refined" && note.speakers.count == 1)
    }

    @Test func automaticPassReusesTextAndNeverOverwritesEdits() {
        var flow = FileWorkflow()
        var note = Meeting(title: "Test", origin: .room)
        #expect(flow.needsLocalPass(note))
        let id = note.addSpeaker()
        note.utterances = [Utterance(speaker: id, start: 0, end: 1, text: "Sample", track: .microphone)]
        #expect(!flow.needsLocalPass(note))
        flow.transcribe = .always
        #expect(flow.needsLocalPass(note))
        note.utterances[0].edited = true
        #expect(!flow.needsLocalPass(note))
    }

    @Test func importCanSkipAnalysisAndKeepsTwoIndependentAudioSources() async throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: path, key: SymmetricKey(size: .bits256))
        let app = Workspace(demo: false)
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        defer { app.shutdown(); try? FileManager.default.removeItem(at: path) }
        var note = Meeting(title: "Test", origin: .imported)
        note.tracks = [.imported]
        note.duration = 6
        try #require(app.insert(note))
        let original = vault.audio(.imported, for: note.id)
        #expect(vault.audio(.imported, for: note.id, enhanced: true) == original)
        let file = try AudioFiles.writableFile(original)
        let frame = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000))
        frame.frameLength = 16000
        let data = try #require(frame.int16ChannelData?[0])
        for i in 0..<16000 { data[i] = Int16(5000 * sin(Double(i) * .pi * 220 / 8000)) }
        for _ in 0..<6 { try file.write(from: frame) }
        file.close()
        let before = try Data(contentsOf: original)
        var prefs = Preferences()
        prefs.workflow.shared.enhance = .always
        prefs.workflow.shared.transcribe = .off
        prefs.workflow.shared.summarize = false
        prefs.workflow.recognizeImports = false
        try await app.prepareTracks(note.id, settings: prefs)
        let enhanced = vault.audio(.imported, for: note.id, enhanced: true)
        #expect(enhanced != original && vault.hasEnhancedAudio(.imported, for: note.id))
        #expect(try Data(contentsOf: original) == before)
        #expect(app.meeting(note.id)?.audioQuality?[AudioTrack.imported.rawValue]?.enhanced == true)
        let count = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "another-model")) { _, _, url in
            count.withLock { $0 += 1 }
            #expect(url != nil)
            return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"One"},{"speaker":"B","start":2,"end":3,"text":"Two"}]}"#
        }
        try await app.analyzeImport(note.id, options: prefs, engine: engine, recapEngine: engine)
        #expect(count.withLock { $0 } == 0)
        prefs.workflow.shared.transcribe = .automatic
        try await app.analyzeImport(note.id, options: prefs, engine: engine, recapEngine: engine)
        let saved = try #require(app.meeting(note.id))
        #expect(count.withLock { $0 } == 1 && saved.recap.isEmpty)
        #expect(saved.speakers.count == 1 && saved.utterances.map(\.text) == ["One", "Two"])
        try await app.compressTracks(note.id, settings: prefs)
        let files = [false, true].map { vault.audio(.imported, for: note.id, enhanced: $0) }
        #expect(files[0] != files[1] && files.allSatisfy { $0.pathExtension == "m4a" })
        try vault.removeAudio(note.id)
        #expect(!vault.hasEnhancedAudio(.imported, for: note.id))
        #expect((files + [original, enhanced]).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }
}
