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

    @Test func failureCancelsSiblingsAndRemovesScratchFiles() async throws {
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
            try await Task.sleep(for: .seconds(10))
            return #"{"segments":[]}"#
        }
        await #expect(throws: ModelError.http(429)) {
            try await engine.transcribe(note, vault: vault, clipSize: 30)
        }
        let state = calls.withLock { $0 }
        #expect(state.started.count == 5 && state.active == 0)
        #expect(state.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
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
