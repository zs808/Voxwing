import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchEngine

struct ConcurrentTranscriptTests {
    private struct Calls: Sendable {
        var peak = 0
        var active = 0
        var started = Set<Int>()
        var completed: [Int] = []
        var files: [URL] = []
        var progress: [String] = []
        var updates: [TranscriptClip] = []

        mutating func begin(_ clip: Int, _ url: URL) {
            files.append(url)
            active += 1
            peak = max(peak, active)
            started.insert(clip)
        }
    }

    private func fixture(clips: Int) throws -> (NotebookVault, Meeting) {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: home, key: SymmetricKey(size: .bits256))
        var note = Meeting(title: "Synthetic", origin: .imported)
        note.tracks = [.imported]
        try vault.save(note)
        let file = try AudioFiles.writableFile(vault.audio(.imported, for: note.id))
        defer { file.close() }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 480_000))
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<clips {
            buffer.int16ChannelData?[0].update(repeating: Int16(index + 1), count: Int(buffer.frameLength))
            try file.write(from: buffer)
        }
        return (vault, note)
    }

    private static func index(_ file: URL) throws -> Int {
        let f = try AVAudioFile(forReading: file, commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1))
        try f.read(into: buffer, frameCount: 1)
        return Int(try #require(buffer.int16ChannelData?[0][0])) - 1
    }

    @Test(arguments: [ModelProvider.codex, .openAI])
    func twentyOneClipsCompleteOutOfOrderButKeepTheRecordingClock(provider: ModelProvider) async throws {
        let (vault, note) = try fixture(clips: 21)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex(Calls())
        let engine = NotebookIntelligence(config: .init(provider: provider, model: "gpt-6.3-astra", api: .responses),
            audioRequest: { _, _, url, _, delta in
                let i = try Self.index(url)
                calls.withLock { $0.begin(i, url) }
                defer { calls.withLock { $0.active -= 1; $0.completed.append(i) } }
                delta?(#"{"segments":[{"speaker":"A","start":0,"end":1,"text":"预"#)
                delta?(#"览"}"#)
                for _ in 0..<500 {
                    // Keep the first clip open until another worker has already started clip six.
                    if calls.withLock({ $0.started.count >= (i == 0 ? 6 : 5) }) { break }
                    try await Task.sleep(for: .milliseconds(3))
                }
                try await Task.sleep(for: .milliseconds(10))
                return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"\#(i)"}]}"#
            }) { _, _, _ in throw ModelError.codexFailed }
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 30, preview: { event in
            calls.withLock { $0.updates.append(event) }
        }, progress: { text in calls.withLock { $0.progress.append(text) } })
        let state = calls.withLock { $0 }
        #expect(state.peak == 5 && state.active == 0)
        #expect(state.completed.first != 0 && state.started.count == 21 && state.completed.count == 21)
        #expect(state.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(state.updates.filter(\.isFinal).count == 21)
        #expect(state.updates.filter { !$0.isFinal && $0.lines.first?.text == "预览" }.count == 21)
        #expect(state.progress.count == 22)
        #expect(state.progress.first?.contains("0 of 21") == true && state.progress.last?.contains("21 of 21") == true)
        #expect(draft.utterances.map(\.start) == (0..<21).map { Double($0 * 30) })
        #expect(draft.utterances.map(\.text) == (0..<21).map(String.init))
        #expect(draft.speakers.count == 21)
    }

    @Test func rateLimitDrainsSiblingsAndDoesNotRefillWindow() async throws {
        let (vault, note) = try fixture(clips: 8)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex(Calls())
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { _, _, file in
            let url = try #require(file)
            let index = try Self.index(url)
            calls.withLock { $0.begin(index, url) }
            defer { calls.withLock { $0.active -= 1 } }
            if index == 0 {
                for _ in 0..<300 where calls.withLock({ $0.started.count }) < 5 { try await Task.sleep(for: .milliseconds(5)) }
                throw ModelError.http(429)
            }
            try await Task.sleep(for: .milliseconds(150))
            return #"{"segments":[{"start":0,"end":1,"text":"ok"}]}"#
        }
        await #expect(throws: ModelError.http(429)) {
            try await engine.transcribe(note, vault: vault, clipSize: 30)
        }
        let state = calls.withLock { $0 }
        #expect(state.started.count == 5 && state.active == 0)
        let saved = try await PendingTranscription.load(note.id, vault: vault)
        #expect(saved?.completed == 4 && saved?.canShorten == false)
        #expect(state.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func aFailedClipCannotDiscardCompletedClipsOrReplaceTheOriginal() async throws {
        let (vault, original) = try fixture(clips: 7)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        var note = original
        let person = note.addSpeaker(name: "Original")
        note.utterances = [Utterance(speaker: person, start: 0, end: 1, text: "original words", track: .imported)]
        note.confirmedVoiceExamples = [note.utterances[0].id]
        note.recap.overview = "Original summary"
        try vault.save(note)
        let config = ModelConfiguration(provider: .openAI, model: "gpt-6.3-astra")
        let calls = Mutex<[Int]>([])
        let engine = NotebookIntelligence(config: config, audioRequest: { _, _, url, _, delta in
            let i = try Self.index(url)
            calls.withLock { $0.append(i) }
            if i == 1 {
                delta?(#"{"segments":[{"speaker":"A","start":0,"end":1,"text":"never store this"}"#)
                throw ModelError.invalidResponse
            }
            try await Task.sleep(for: .milliseconds(50))
            return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"verified \#(i)"}]}"#
        }) { _, _, _ in throw ModelError.network }
        let input = note
        await #expect(throws: ModelError.invalidResponse) {
            try await engine.transcribe(input, vault: vault, clipSize: 30, preview: { _ in })
        }
        #expect(calls.withLock { $0.sorted() } == Array(0..<7))
        let saved = try #require(try vault.processing(TranscriptCheckpoint.State.self, file: .transcription, for: note.id))
        #expect(saved.summary.completed == 6 && saved.summary.total == 7)
        #expect(saved.tracks[.imported]?.slots[1].result == nil)
        #expect(try vault.load().meetings.first == note)
        let encrypted = try Data(contentsOf: vault.directory(for: note.id).appending(path: "PendingTranscript.v1"))
        #expect(encrypted.range(of: Data("verified".utf8)) == nil)
        let restarted = NotebookIntelligence(config: config) { _, _, file in
            let i = try Self.index(try #require(file))
            #expect(i == 1)
            calls.withLock { $0.append(i) }
            return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"recovered"}]}"#
        }
        let draft = try await restarted.transcribe(input, vault: vault, clipSize: 30, resuming: saved.id)
        #expect(calls.withLock { $0.count } == 8)
        #expect(draft.utterances.map(\.start) == [0,30,60,90,120,150,180])
        #expect(draft.utterances[1].text == "recovered" && draft.speakers.count == 7)
        #expect(try await PendingTranscription.load(note.id, vault: vault) == nil)
        #expect(try vault.load().meetings.first == note)
    }

    @Test func shorteningIsExplicitAndOnlyAffectsTheFailedRange() async throws {
        let (vault, note) = try fixture(clips: 6)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let config = ModelConfiguration(provider: .openAI, model: "gpt-6.3-astra")
        let calls = Mutex<[Int]>([])
        let engine = NotebookIntelligence(config: config) { _, _, file in
            let url = try #require(file)
            let i = try Self.index(url)
            calls.withLock { $0.append(i) }
            if i == 2, try AudioFiles.duration(url) > 30 { throw ModelError.timedOut }
            return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"ok"}]}"#
        }
        await #expect(throws: ModelError.timedOut) { try await engine.transcribe(note, vault: vault, clipSize: 60) }
        let progress = try #require(try await PendingTranscription.load(note.id, vault: vault))
        #expect(progress.completed == 2 && progress.total == 3 && progress.canShorten)
        #expect(calls.withLock { $0.sorted() } == [0, 2, 4])
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 60, resuming: progress.id, shortenFailed: true)
        #expect(calls.withLock { $0.sorted() } == [0, 2, 2, 3, 4])
        #expect(draft.utterances.map(\.start) == [0, 60, 90, 120])
    }

    @Test func refusesToResumeDifferentAudioOrModelBeforeAnyUpload() async throws {
        let (vault, note) = try fixture(clips: 2)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let config = ModelConfiguration(provider: .openAI, model: "first")
        let broken = NotebookIntelligence(config: config) { _, _, _ in throw ModelError.network }
        await #expect(throws: ModelError.network) { try await broken.transcribe(note, vault: vault) }
        let pending = try #require(try await PendingTranscription.load(note.id, vault: vault))
        let calls = Mutex(0)
        func client(_ model: String) -> NotebookIntelligence {
            NotebookIntelligence(config: .init(provider: .openAI, model: model)) { _, _, _ in
                calls.withLock { $0 += 1 }
                throw ModelError.network
            }
        }
        let different = client("second")
        await #expect(throws: TranscriptRecoveryError.changed) {
            try await different.transcribe(note, vault: vault, resuming: pending.id)
        }
        let url = vault.audio(.imported, for: note.id)
        let handle = try FileHandle(forUpdating: url)
        try handle.seek(toOffset: 60_000)
        try handle.write(contentsOf: Data([7, 7, 7, 7]))
        try handle.close()
        let same = client("first")
        await #expect(throws: TranscriptRecoveryError.changed) {
            try await same.transcribe(note, vault: vault, resuming: pending.id)
        }
        #expect(calls.withLock { $0 } == 0)
        try vault.removeAudio(note.id)
        #expect(try await PendingTranscription.load(note.id, vault: vault) == nil)
    }

    @Test func completeFirstTurnSurvivesAmbiguousPairFailure() async throws {
        let (vault, note) = try fixture(clips: 2)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture"),
            pairRequest: { _, _, _, _, _, finish in
                try finish(0, #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"first"}]}"#)
                throw ModelError.incomplete
            }) { _, _, file in
                let i = try Self.index(try #require(file))
                #expect(i == 1)
                return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"second"}]}"#
            }
        await #expect(throws: ModelError.incomplete) {
            try await engine.transcribe(note, vault: vault, clipSize: 30, continuePairs: true)
        }
        let pending = try #require(try await PendingTranscription.load(note.id, vault: vault))
        #expect(pending.completed == 1)
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 30, continuePairs: true, resuming: pending.id)
        #expect(draft.utterances.map(\.text) == ["first", "second"])
        #expect(draft.speakers.count == 2)
    }

    @Test func userCancellationStopsTheWholeWindowBeforeRefill() async throws {
        let (vault, note) = try fixture(clips: 7)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex(Calls())
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra")) { _, _, file in
            let url = try #require(file)
            let index = try Self.index(url)
            calls.withLock { $0.begin(index, url) }
            defer { calls.withLock { $0.active -= 1 } }
            try await Task.sleep(for: .seconds(10))
            return #"{"segments":[]}"#
        }
        let job = Task { try await engine.transcribe(note, vault: vault, clipSize: 30) }
        for _ in 0..<500 where calls.withLock({ $0.active }) < 5 { try await Task.sleep(for: .milliseconds(5)) }
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        let state = calls.withLock { $0 }
        #expect(state.peak == 5 && state.started.count == 5 && state.active == 0)
        #expect(state.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func pairedClipsKeepTheirClockAndOnlyShareLabelsInsideOneConversation() async throws {
        let (vault, note) = try fixture(clips: 5)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex(Calls())
        let a = #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"a"},{"speaker":"B","start":2,"end":3,"text":"b"}]}"#
        let b = #"{"segments":[{"speaker":"B","start":0,"end":1,"text":"b!"},{"speaker":"C","start":2,"end":3,"text":"c"}]}"#
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "audio-model"),
            pairRequest: { _, first, second, _, delta, finish in
                let i = try Self.index(first)
                #expect(i == 0 || i == 2)
                #expect(try Self.index(second) == i + 1)
                calls.withLock { $0.files += [first, second] }
                try finish(0, a)
                delta(1, b)
                try finish(1, b)
            }) { _, _, file in
                let url = try #require(file)
                #expect(try Self.index(url) == 4)
                return a
            }
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 30, continuePairs: true, preview: { event in
            calls.withLock { $0.updates.append(event) }
        }, progress: { message in calls.withLock { $0.progress.append(message) } })
        let state = calls.withLock { $0 }
        #expect(state.progress.count == 6)
        #expect(state.progress.enumerated().allSatisfy { $0.element.contains("\($0.offset) of 5") })
        #expect(state.files.count == 4 && state.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        let clips = state.updates.filter(\.isFinal).sorted { $0.index < $1.index }
        #expect(clips.map(\.pairStart) == [0, 0, 2, 2, nil])
        #expect(clips.map { $0.lines.first?.start } == [0, 30, 60, 90, 120])
        #expect(clips[0].lines.last?.speakerID == clips[1].lines.first?.speakerID)
        #expect(clips[0].lines.last?.speakerID != clips[2].lines.last?.speakerID)
        #expect(state.updates.filter { !$0.isFinal }.count == 2)
        #expect(draft.speakers.count == 8)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FINCHAUDIO_TEST_LONG"] == "1"))
    func fifteenMinuteClipFitsAfterCompressionAndPreservesTheTail() async throws {
        let (vault, note) = try fixture(clips: 31)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "audio-model"),
            pairRequest: { _, first, second, _, _, finish in
                #expect(try AudioFiles.duration(first) == 900)
                #expect(try AudioFiles.duration(second) == 30)
                if AudioCompression.lame != nil {
                    let mp3 = try AudioCompression.mp3(first, kbps: 32)
                    defer { try? FileManager.default.removeItem(at: mp3) }
                    #expect(try Data(contentsOf: mp3).count < 4_000_000)
                }
                try finish(0, #"{"segments":[{"speaker":"A","start":895,"end":900,"text":"end"}]}"#)
                try finish(1, #"{"segments":[{"speaker":"B","start":26,"end":30,"text":"tail"}]}"#)
            }) { _, _, _ in throw ModelError.codexFailed }
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 900, continuePairs: true)
        #expect(draft.utterances.map(\.start) == [895, 926])
        #expect(draft.utterances.last?.end == 930)
    }

    @Test func streamRespectsEscapesReferencesAndTimeBounds() throws {
        var stream = TranscriptStream()
        #expect(stream.append(#"{"segments":[{"speaker":"R1","start":1,"end":2,"text":"中 } \"#,
                              range: 90..<120, index: 3, referenceCount: 1) == nil)
        let decoded = stream.append(#""文\" [{]"},{"speaker":"A","start":2,"end":3,"text":"下句"}]}"#,
                                    range: 90..<120, index: 3, referenceCount: 1)
        let emitted = try #require(decoded)
        #expect(emitted.map(\.text) == [#"中 } "文" [{]"#, "下句"])
        #expect(emitted.first?.start == 91 && emitted.first?.speakerID == -1)
        #expect(emitted.last?.speakerID != emitted.first?.speakerID)
        var invalid = TranscriptStream()
        #expect(invalid.append(#"{"segments":[{"start":-1,"end":1,"text":"Invalid"}]}"#,
                               range: 0..<10, index: 0, referenceCount: 0) == nil)
        var unrelated = TranscriptStream()
        #expect(unrelated.append(#"{"other":[{"start":0,"end":1,"text":"Invalid"}]}"#,
                                 range: 0..<10, index: 0, referenceCount: 0) == nil)
    }
}
