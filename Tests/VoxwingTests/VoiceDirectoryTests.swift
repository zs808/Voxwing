import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchAudio
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct VoiceDirectoryTests {
    private func scratch() throws -> Workspace {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        app.vault = try NotebookVault(directory: home, key: SymmetricKey(size: .bits256))
        app.sessionGate = SessionGate(consoleReady: { true })
        return app
    }

    @Test func contactsMigrateAndRequireDeliberateSampleSelection() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let person = KnownVoice(name: "Alex", vector: [Float](repeating: 0.1, count: 256))
        let legacy = try JSONDecoder().decode(KnownVoice.self, from: JSONEncoder().encode(person))
        #expect(legacy.samples == [person.vector] && legacy.referenceMP3 == nil)
        app.knownVoices = [legacy]
        let audio = Data("reference only".utf8)
        try app.enroll(name: "Alex", vector: [Float](repeating: 0.2, count: 256), contact: person.id, reference: audio)
        let loaded = try #require(try vault.loadVoices().first)
        #expect(loaded.id == person.id && loaded.samples.count == 2 && loaded.referenceMP3 == audio)
        #expect(app.knownVoices.voiceProfiles.map(\.id) == [person.id, person.id])
        var choice = CaptureChoice(mode: .live, writer: .codex, confirmed: true)
        #expect(try choice.plan(in: app.preferences, localOnly: false, contacts: [loaded])?.references.isEmpty == true)
        choice.referenceIDs = [person.id]
        #expect(try choice.plan(in: app.preferences, localOnly: false, contacts: [loaded])?.references == [loaded])
        #expect(throws: IntelligenceFailure.privacy) { _ = try choice.plan(in: app.preferences, localOnly: true, contacts: [loaded]) }
        try app.editVoice(loaded, name: "Avery", department: "Design", removeReference: true)
        let revised = try #require(try vault.loadVoices().first)
        #expect(revised.displayName == "Avery · Design" && revised.samples.count == 2 && revised.referenceMP3 == nil)
        #expect(throws: IntelligenceFailure.privacy) { _ = try choice.plan(in: app.preferences, localOnly: false, contacts: [revised]) }
    }

    @Test func knownVoicesPersistAcrossClipsAndAnonymousLabelsStayLocal() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let note = Meeting(title: "Room", origin: .room)
        try #require(app.insert(note))
        let live = LiveSession(id: note.id, app: nil, microphone: true, room: true)
        let person = KnownVoice(name: "Alex", vector: [])
        for offset in [0.0, 10.0] {
            let turns = try AudioTranscript.decode(#"{"segments":[{"speaker":"R1","start":0,"end":2,"text":"First"},{"speaker":"A","start":2,"end":4,"text":"Second"}]}"#,
                                                   range: offset..<(offset + 5), clip: 0, referenceCount: 1)
            app.acceptTurns(turns, source: .microphone, in: live, references: [person])
        }
        let captured = try #require(app.meeting(note.id))
        #expect(live.unresolved && captured.speakers.count == 3)
        #expect(captured.speakers.first?.suggestedName == "Alex" && captured.speakers.first?.name == "")
        #expect(captured.utterances[0].speaker == captured.utterances[2].speaker)
        #expect(captured.utterances[1].speaker != captured.utterances[3].speaker)
        #expect(!captured.export(.json).contains("Alex"))
    }

    @Test func removingAReferenceStopsLiveAndQueuedDelivery() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var person = KnownVoice(name: "Alex", vector: [1])
        person.referenceMP3 = Data([1])
        app.preferences.matchVoices = true
        app.knownVoices = [person]
        let choice = CaptureChoice(mode: .live, writer: .codex, confirmed: true, referenceIDs: [person.id])
        let plan = try #require(try choice.plan(in: app.preferences, localOnly: false, contacts: [person]))
        let live = LiveSession(id: UUID(), app: nil, microphone: true, room: true, plan: plan)
        let pending = LiveSession(id: UUID(), app: nil, microphone: true, room: true, plan: plan)
        app.session = live
        app.pendingVoiceSessions[pending.id] = pending
        #expect(live.delivering && pending.delivering)
        try app.editVoice(person, name: person.name, department: "", removeReference: true)
        #expect(!live.delivering && !pending.delivering)
    }

    @Test func conflictingMatchesAndUnmappedCodesStayAnonymous() throws {
        var note = Meeting(title: "Test", origin: .imported)
        let id = note.addSpeaker()
        note.speakers[0].suggestVoice(KnownVoice(name: "Alex", vector: []), similarity: nil)
        let line = Utterance(speaker: id, start: 0, end: 4, text: "Trial", track: .imported)
        note.utterances = [line]
        var local = note.speakers[0]
        local.suggestVoice(KnownVoice(name: "Other", vector: []), similarity: 0.9)
        var draft = TranscriptDraft(speakers: [local], utterances: [line], enrollmentVectors: [:])
        draft.reconcileSuggestions(from: note)
        #expect(draft.speakers.first?.suggestedName == nil)
        #expect(draft.speakers.first?.voiceSuggestion == nil)
        let raw = #"{"segments":[{"speaker":"R2","start":0,"end":1,"text":"First"},{"start":1,"end":2,"text":"Second"}]}"#
        let first = try AudioTranscript.decode(raw, range: 0..<3, clip: 0, referenceCount: 1)
        let second = try AudioTranscript.decode(raw, range: 3..<6, clip: 1, referenceCount: 1)
        let labels = (first + second).compactMap(\.speakerID)
        #expect(Set(labels).count == 4 && labels.allSatisfy { $0 > 0 })
    }

    @Test func importSendsEachClipOnceAndSummarizesOnlyText() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Recording", origin: .imported)
        note.tracks = [.imported]
        note.duration = 32
        try #require(app.insert(note))
        let url = vault.audio(.imported, for: note.id)
        let file = try AudioFiles.writableFile(url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.int16ChannelData?[0].update(repeating: 12, count: 512_000)
        try file.write(from: buffer)
        file.close()
        var person = KnownVoice(name: "Private Contact", vector: [])
        person.department = "Private Dept"
        let calls = Mutex<[Bool]>([])
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra"), references: [person]) { rules, text, clip in
            calls.withLock { $0.append(clip != nil) }
            #expect(!(rules + text).contains("Private Contact") && !(rules + text).contains("Private Dept"))
            if clip != nil {
                #expect(rules.contains("R1"))
                return #"{"segments":[{"speaker":"R1","start":0,"end":1,"text":"Trial"}]}"#
            }
            #expect(text.contains("Trial"))
            return #"{"overview":"Summary","items":[]}"#
        }
        var options = Preferences()
        options.audioClipSeconds = 30
        try await app.analyzeImport(note.id, options: options, engine: engine)
        #expect(calls.withLock { $0 } == [true, true, false])
        let result = try #require(app.meeting(note.id))
        #expect(result.speakers.count == 1 && result.speakers.first?.suggestedName == person.name)
        #expect(result.utterances.map(\.start) == [0, 30])
        #expect(result.recap.overview == "Summary")
    }
}
