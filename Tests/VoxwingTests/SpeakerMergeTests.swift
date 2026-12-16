import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct SpeakerMergeTests {
    private func fixture(count: Int = 4) throws -> (Workspace, NotebookVault, Meeting) {
        let app = Workspace(demo: false)
        let vault = try NotebookVault(directory: .temporaryDirectory.appending(path: UUID().uuidString),
                                      key: SymmetricKey(size: .bits256))
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        app.installed.remove(.speakers)
        var note = Meeting(title: "Secret meeting", origin: .imported)
        note.tracks = [.imported]
        for i in 0..<count {
            let id = note.addSpeaker()
            let start = Double(i * 4)
            note.utterances.append(Utterance(speaker: id, start: start, end: start + 3.6,
                                             text: "Confidential", track: .imported, modelClip: i / 2))
        }
        note.duration = Double(count * 4)
        try #require(app.insert(note))
        let file = try AudioFiles.writableFile(vault.audio(.imported, for: note.id))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 64_000))
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<count {
            buffer.int16ChannelData?[0].update(repeating: Int16(i + 1), count: 64_000)
            try file.write(from: buffer)
        }
        file.close()
        return (app, vault, note)
    }

    @Test func choicesAreExclusiveAndConsentIsScoped() throws {
        var choice = SpeakerMergeChoice()
        let options = Preferences()
        #expect(choice.speakerLimit == nil)
        guard case .local = try choice.plan(in: options, localOnly: true, speakersInstalled: true) else {
            Issue.record("Local must never create a model request")
            return
        }
        choice.method = .astra
        #expect(!choice.allowed(localOnly: false, speakersInstalled: true))
        choice.confirmed = true
        #expect(throws: IntelligenceFailure.privacy) {
            _ = try choice.plan(in: options, localOnly: true, speakersInstalled: true)
        }
        guard case .astra(let engine) = try choice.plan(in: options, localOnly: false, speakersInstalled: false) else {
            Issue.record("Astra must not require local assets")
            return
        }
        #expect(engine.config.model == "gpt-6.3-astra" && engine.config.provider == .codex)
        choice.countText = "6"
        #expect(!choice.confirmed && choice.speakerLimit == 6)
        choice.confirmed = true
        choice.writer = .openAI
        #expect(!choice.confirmed)
        choice.countText = "0"
        #expect(!choice.validCount)
        var file = ImportChoice(source: .codex, merge: .local, confirmed: true)
        let local = try #require(try file.plan(in: options, contacts: [], speakersInstalled: true))
        if case .local = local.alignment {} else { Issue.record("Wrong alignment route") }
        file.merge = .astra
        #expect(!file.canImport)
        file.confirmed = true
        let cloud = try #require(try file.plan(in: options, contacts: [], speakersInstalled: false))
        #expect(!cloud.primary.options.speakerSeparation)
        if case .astra = cloud.alignment {} else { Issue.record("Wrong alignment route") }
        file.source = .local
        #expect(file.merge == nil && !file.confirmed && !file.sendsData)
    }

    @Test func blindMergeUsesOnlySamplesAndRestoresOriginal() async throws {
        let (app, vault, note) = try fixture()
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let urls = Mutex<[URL]>([])
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { rules, input, clip in
            let audio = try #require(clip)
            urls.withLock { $0.append(audio) }
            #expect(!rules.contains("user reports") && !input.contains("Confidential") && !input.contains("Secret"))
            #expect(try AudioFiles.duration(audio) == 16)
            let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatInt16, interleaved: false)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 64_000))
            var pcm: [Int16] = []
            while pcm.count < 256_000 {
                try file.read(into: buffer, frameCount: 64_000)
                try #require(buffer.frameLength > 0)
                let samples = try #require(buffer.int16ChannelData?[0])
                pcm.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            }
            for i in 0..<4 {
                let start = i * 64_000
                #expect(pcm[start] == Int16(i + 1))
                #expect(pcm[start + 49_600] == 0 && pcm[start + 63_999] == 0)
            }
            return #"{"labels":{"1":"A","2":"B","3":"B","4":"A"},"lowConfidence":[]}"#
        }
        app.alignSpeakers(note.id, using: .astra(engine))
        await app.jobs[note.id]?.value
        let result = try #require(app.meeting(note.id))
        #expect(result.utterances.map(\.speaker) == ["p1", "p2", "p2", "p1"])
        #expect(result.utterances.map(\.text) == note.utterances.map(\.text))
        #expect(result.speakerChanges?.changed == 2 && result.speakerChanges?.first.start == 8)
        #expect(result.speakerBreakdown == SpeakerMergeBreakdown(groups: 2, uncertain: 0, conflicts: 0, skipped: 0))
        #expect(try vault.load().meetings.first?.speakerBreakdown == result.speakerBreakdown)
        #expect(app.voiceComparisonStarted[note.id] == nil)
        #expect(urls.withLock { $0.count == 1 && !FileManager.default.fileExists(atPath: $0[0].path) })
        app.restoreTranscript(note.id)
        #expect(app.meeting(note.id)?.utterances == note.utterances)
        #expect(app.meeting(note.id)?.speakerChanges == nil)
        #expect(app.meeting(note.id)?.speakerBreakdown == nil)
        app.restoreTranscript(note.id)
        #expect(app.meeting(note.id)?.speakerBreakdown == result.speakerBreakdown)
    }

    @Test func onlyValidatedBatchesCountAndAnchorsAreNotCountedTwice() async throws {
        let (app, vault, note) = try fixture(count: 121)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let messages = Mutex<[String]>([])
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra"),
            voiceRequest: { _, _, _, phase in
                let number = calls.withLock { $0 += 1; return $0 }
                phase(.connecting)
                phase(.waiting)
                phase(.reasoning)
                phase(.reasoning)
                phase(.answering)
                phase(.waiting)
                if number == 2 { return #"{"labels":{"1":"D","2":"E","3":"D"},"lowConfidence":[]}"# }
                let first = ["A", "A", "B", "C", "B"]
                let labels = Dictionary(uniqueKeysWithValues: (1...120).map { (String($0), $0 <= 5 ? first[$0-1] : "?") })
                let data = try JSONSerialization.data(withJSONObject: ["labels": labels, "lowConfidence": [Int]()] as [String: Any])
                return String(decoding: data, as: UTF8.self)
            }, generate: { _, _, _ in throw ModelError.invalidResponse })
        let result = try await engine.compareVoices(note, vault: vault, progress: { message in
            messages.withLock { $0.append(message) }
        })
        let statuses = messages.withLock { $0 }
        #expect(calls.withLock { $0 } == 2)
        #expect(result.merges == ["p5": "p3", "p121": "p3"])
        #expect(result.breakdown == SpeakerMergeBreakdown(groups: 2, uncertain: 115, conflicts: 2, skipped: 0))
        let first = String(format: String(localized: "Batch %@ · %@ of %@ labels checked"), "1", "0", "121")
        let second = String(format: String(localized: "Batch %@ · %@ of %@ labels checked"), "2", "120", "121")
        let stages = ["Extracting audio", "Preparing the Astra request", "Connecting to Astra", "Waiting for Astra to respond",
                      "Comparing voices with Astra", "Receiving speaker groups", "Checking speaker groups and timing"]
        let expected = [first, second].flatMap { detail in stages.map { NSLocalizedString($0, comment: "") + " · " + detail } }
        #expect(statuses == [String(localized: "Selecting voice samples")] + expected)
    }

    @Test func uncertainInvalidOrPrivateResultsNeverFallBack() async throws {
        let (app, vault, note) = try fixture()
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "gpt-6.3-astra", api: .responses)) { rules, _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 {
                #expect(rules.contains("at most 6 speakers"))
                return #"{"labels":{"1":"A","2":"B","3":"B","4":"?"},"lowConfidence":[3,4]}"#
            }
            return #"{"labels":{"1":"A","2":"A"},"lowConfidence":[]}"#
        }
        var privateNote = note
        privateNote.localOnly = true
        await #expect(throws: IntelligenceFailure.privacy) { try await engine.alignRecording(privateNote, vault: vault) }
        #expect(try await engine.alignRecording(note, vault: vault, speakerLimit: 6).isEmpty)
        app.alignSpeakers(note.id, using: .astra(engine))
        await app.jobs[note.id]?.value
        let current = try #require(app.meeting(note.id))
        #expect(calls.withLock { $0 } == 2)
        #expect(current.previousTranscript == nil && current.utterances == note.utterances)
        #expect(app.voiceComparisonStarted[note.id] == nil)
        #expect(current.warnings.contains(ModelError.invalidResponse.localizedDescription))
    }

    @Test func protectManualAndOverlappingTurnsAndConflictingClips() async throws {
        let (app, vault, original) = try fixture(count: 8)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = original
        note.rename("p5", to: "Private")
        note.speakers[5].suggestedName = "Private"
        note.utterances[6].edited = true
        note.utterances[7].overlap = true
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { rules, input, clip in
            #expect(!(rules + input).contains("Private"))
            let url = try #require(clip)
            #expect(try AudioFiles.duration(url) == 16)
            return #"{"labels":{"1":"A","2":"A","3":"B","4":"B"},"lowConfidence":[]}"#
        }
        #expect(try await engine.alignRecording(note, vault: vault).isEmpty)
    }

    @Test func aConflictKeepsOnlyDisputedAliasesSeparate() async throws {
        let (app, vault, note) = try fixture(count: 6)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { _, _, _ in
            #"{"labels":{"1":"A","2":"A","3":"A","4":"B","5":"A","6":"B"},"lowConfidence":[]}"#
        }
        let links = try await engine.alignRecording(note, vault: vault)
        #expect(links == ["p5":"p3", "p6":"p4"])
    }

    @Test func failedAstraImportPreservesRawTranscriptWithoutLocalRetry() async throws {
        let (app, vault, note) = try fixture(count: 9)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.change(note.id) { $0.utterances = []; $0.speakers = [] }
        var options = Preferences()
        options.audioClipSeconds = 30
        options.speakerSeparation = true
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { rules, _, url in
            calls.withLock { $0 += 1 }
            if rules.contains("Compare speakers") { throw ModelError.network }
            try #require(url != nil)
            return #"{"segments":[{"speaker":"A","start":0,"end":3,"text":"Original"}]}"#
        }
        await #expect(throws: ModelError.network) {
            try await app.analyzeImport(note.id, options: options, engine: engine, recapEngine: engine, alignment: .astra(engine))
        }
        let saved = try #require(try vault.load().meetings.first)
        #expect(calls.withLock { $0 } == 3)
        #expect(saved.utterances.map(\.text) == ["Original", "Original"])
        #expect(saved.speakers.count == 2 && saved.previousTranscript == nil)
    }

    @Test func editsDuringAstraComparisonPreventSaving() async throws {
        let (app, vault, note) = try fixture()
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { _, _, _ in
            await MainActor.run { app.change(note.id) { $0.rename("p1", to: "User edit") } }
            return #"{"labels":{"1":"A","2":"B","3":"B","4":"A"},"lowConfidence":[]}"#
        }
        app.alignSpeakers(note.id, using: .astra(engine))
        await app.jobs[note.id]?.value
        let saved = try #require(app.meeting(note.id))
        #expect(saved.speakers.first?.name == "User edit" && saved.previousTranscript == nil)
        #expect(saved.utterances == note.utterances)
    }
}
