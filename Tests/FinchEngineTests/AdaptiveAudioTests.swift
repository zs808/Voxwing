import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchEngine

struct AdaptiveAudioTests {
    @Test(arguments: [ModelProvider.openAI, .codex, .openRouter, .compatible, .localCompatible, .ollama])
    func noProviderGate(_ provider: ModelProvider) {
        let config = ModelConfiguration(provider: provider, model: "custom-audio")
        let plan = TranscriptionPlan(config: config, kbps: nil, requested: 0, references: 0)
        #expect(plan.ranges(duration: 629.0005) == [0..<629.0005])
        let manual = TranscriptionPlan(config: config, kbps: nil, requested: 300, references: 0)
        #expect(manual.ranges(duration: 629.0005) == [0..<300, 300..<600, 600..<629.0005])
    }

    @Test(arguments: [ModelProvider.openAI, .codex])
    func astraLimitsAndBalancedTracks(_ provider: ModelProvider) {
        let config = ModelConfiguration(provider: provider, model: "gpt-6.3-astra")
        for bitrate: Int? in [nil, 32] {
            let plan = TranscriptionPlan(config: config, kbps: bitrate, requested: 0, references: 6)
            #expect(plan.ranges(duration: 1200) == [0..<1200])
            #expect(plan.ranges(duration: 1201) == [0..<600.5, 600.5..<1201])
            #expect(plan.conversationBudget < 1800)
            let pieces = plan.ranges(duration: 7980.0005)
            #expect(pieces.count == 7)
            #expect(pieces.allSatisfy { (1139...1141).contains($0.upperBound - $0.lowerBound) })
            #expect(pieces.first?.lowerBound == 0 && pieces.last?.upperBound == 7980.0005)
            #expect(zip(pieces, pieces.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        }
        #expect(1200 * 32_000 + 4096 <= config.audioByteLimit)
        #expect(4 * ((config.audioByteLimit + 2) / 3) + 23 <= 50 * 1_024 * 1_024)
    }

    @Test func responsesLimitsCoverAliasesAndSeparateAstraWithoutChangingRecaps() {
        let other = ModelConfiguration(provider: .openAI, model: "alias")
        #expect(TranscriptionPlan(config: other, kbps: 32, requested: 0, references: 0).maximum == 1200)
        let config = ModelConfiguration(provider: .openAI, model: "recap", speech: .init(model: "gpt-6.3-astra"),
                                        supportsAudio: false, contextWindow: 4096)
        #expect(config.transcriber.model == "gpt-6.3-astra")
        #expect(config.transcriber.speech == nil && config.transcriber.api == .responses)
        #expect(config.transcriber.contextWindow == nil && config.transcriber.supportsAudio == true)
        #expect(config.model == "recap" && config.contextWindow == 4096)
        #expect(NotebookIntelligence(config: config).supportsTranscriptPreview)
    }

    @Test func modelLimitsAndFallbackCacheAreScoped() async {
        func plan(_ model: String, requested: Double = 0, context: Int? = nil, output: Int? = nil) -> TranscriptionPlan {
            TranscriptionPlan(config: .init(provider: .openAI, model: model, contextWindow: context,
                                            maxAudioSeconds: 800, maxOutputTokens: output),
                              kbps: nil, requested: requested, references: 0)
        }
        #expect(plan("a").maximum == 800)
        #expect(plan("a", context: 8192).maximum < 300)
        #expect(plan("a", output: 4096).maximum < 200)
        let limits = TranscriptionLimits()
        await limits.verified(plan("a").key, seconds: 600, now: 100)
        #expect(await limits.maximum(plan("a").key, now: 200) == 600)
        #expect(await limits.maximum(plan("b").key, now: 200) == nil)
        #expect(await limits.maximum(plan("a").key, now: 700_000) == nil)
        await limits.verified(plan("b").key, seconds: 629.0005 / 2, now: 100)
        let learned = await limits.maximum(plan("b").key, now: 200)
        #expect(plan("b").ranges(duration: 629.0005, learned: learned).count == 2)
        #expect(plan("a", requested: 900).ranges(duration: 750, learned: 600) == [0..<750])
    }

    private func recording(seconds: Double, tracks: [AudioTrack] = [.imported]) throws -> (NotebookVault, Meeting) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: root, key: SymmetricKey(size: .bits256))
        var note = Meeting(title: "Synthetic", origin: tracks.count == 2 ? .call : .imported)
        note.tracks = tracks
        note.duration = seconds
        try vault.save(note)
        for track in tracks {
            let file = try AudioFiles.writableFile(vault.audio(track, for: note.id))
            defer { file.close() }
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
            buffer.int16ChannelData?[0].update(repeating: 10, count: Int(buffer.frameCapacity))
            var remaining = Int((seconds * 16_000).rounded())
            while remaining > 0 {
                buffer.frameLength = min(UInt32(remaining), buffer.frameCapacity)
                try file.write(from: buffer)
                remaining -= Int(buffer.frameLength)
            }
        }
        return (vault, note)
    }

    private static let answer = #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"ok"}]}"#

    @Test(arguments: [ModelProvider.openAI, .codex])
    func twoTracksGetOneRequestEach(_ provider: ModelProvider) async throws {
        let (vault, note) = try recording(seconds: 629.0005, tracks: [.microphone, .system])
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex<[Double]>([])
        let engine = NotebookIntelligence(config: .init(provider: provider, model: "gpt-6.3-astra"),
            audioRequest: { _, _, file, _, delta in
                let seconds = try AudioFiles.duration(file)
                calls.withLock { $0.append(seconds) }
                delta?(Self.answer)
                return Self.answer
            }) { _, _, _ in throw ModelError.invalidResponse }
        _ = try await engine.transcribe(note, vault: vault, preview: { _ in })
        #expect(calls.withLock { $0 } == [629.0005, 629.0005])
    }

    @Test func retryOnlyRejectedRangesAndLearnVerifiedSize() async throws {
        let (vault, note) = try recording(seconds: 90)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex<[Double]>([])
        let progress = Mutex<[String]>([])
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "other"),
            audioRequest: { _, _, file, _, delta in
                let seconds = try AudioFiles.duration(file)
                calls.withLock { $0.append(seconds) }
                delta?(Self.answer)
                if seconds > 45 { throw ModelError.http(413) }
                return Self.answer
            }) { _, _, _ in throw ModelError.invalidResponse }
        let draft = try await engine.transcribe(note, vault: vault, preview: { _ in },
                                                progress: { text in progress.withLock { $0.append(text) } })
        #expect(draft.utterances.map(\.start) == [0, 45])
        #expect(calls.withLock { $0 } == [90, 45, 45])
        #expect(progress.withLock { $0.last?.contains("2 of 2") == true })
        _ = try await engine.transcribe(note, vault: vault)
        #expect(calls.withLock { $0 } == [90, 45, 45, 45, 45])
    }

    @Test(arguments: [ModelError.audioDuration, .audioTooLarge, .contextExceeded])
    func secondTurnRestartsWithoutReplayingFirst(_ failure: ModelError) async throws {
        let (vault, note) = try recording(seconds: 65)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex<[Double]>([])
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "other"),
            audioRequest: { _, _, file, _, _ in
                let seconds = try AudioFiles.duration(file)
                calls.withLock { $0.append(seconds) }
                return Self.answer
            }, pairRequest: { _, _, _, _, _, finish in
                try finish(0, Self.answer)
                throw failure
            }) { _, _, _ in throw ModelError.invalidResponse }
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 60, continuePairs: true)
        #expect(draft.utterances.map(\.start) == [0, 60])
        #expect(calls.withLock { $0 } == [5])
    }

    @Test(arguments: [ModelError.incomplete, .network, .timedOut, .http(429), .refused, .invalidResponse])
    func unrelatedFailuresAreNeverReplayed(_ failure: ModelError) async throws {
        let (vault, note) = try recording(seconds: 31)
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "other"),
            audioRequest: { _, _, _, _, _ in
                calls.withLock { $0 += 1 }
                throw failure
            }) { _, _, _ in throw ModelError.invalidResponse }
        await #expect(throws: failure) { try await engine.transcribe(note, vault: vault) }
        #expect(calls.withLock { $0 } == 1)
    }
}
