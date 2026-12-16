import AVFoundation
import Foundation
import Testing
@testable import FinchEngine

@Suite struct MediaTests {
    @Test func longClipPreservesEverySampleAfterSeeking() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try NotebookVault.makePrivate(home)
        defer { try? FileManager.default.removeItem(at: home) }
        let input = home.appending(path: "source.caf")
        let source = try AudioFiles.writableFile(input)
        let signal = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 416_000))
        signal.frameLength = signal.frameCapacity
        let samples = try #require(signal.int16ChannelData?[0])
        for i in 0..<Int(signal.frameLength) { samples[i] = Int16(truncatingIfNeeded: i) }
        try source.write(from: signal)
        source.close()
        let output = home.appending(path: "clip.wav")
        try AudioFiles.mix([input], start: 9.6, duration: 15, to: output)
        let clip = try AVAudioFile(forReading: output, commonFormat: .pcmFormatInt16, interleaved: false)
        #expect(clip.length == 240_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: clip.processingFormat, frameCapacity: 240_000))
        var frames = 0
        while frames < 240_000 {
            try clip.read(into: buffer, frameCount: UInt32(240_000 - frames))
            try #require(buffer.frameLength > 0)
            let actual = try #require(buffer.int16ChannelData?[0])
            let n = Int(buffer.frameLength)
            try #require(memcmp(actual, samples.advanced(by: 153_600 + frames), n * 2) == 0)
            frames += n
        }
    }

    @Test func importNormalizesAndChunkingPreservesDuration() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try NotebookVault.makePrivate(home)
        defer { try? FileManager.default.removeItem(at: home) }
        let input = home.appending(path: "source.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let file = try AVAudioFile(forWriting: input, settings: format.settings)
        let signal = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 110_250))
        signal.frameLength = signal.frameCapacity
        for i in 0..<Int(signal.frameLength) {
            for channel in 0..<2 { signal.floatChannelData?[channel][i] = sin(Float(i) * 0.1) * 0.4 }
        }
        try file.write(from: signal)
        file.close()

        let normalized = home.appending(path: "imported.caf")
        let seconds = try await AudioFiles.normalize(input, to: normalized)
        #expect(abs(seconds - 2.5) < 0.01)
        let audio = try AVAudioFile(forReading: normalized)
        #expect(audio.fileFormat.sampleRate == 16_000)
        #expect(audio.fileFormat.channelCount == 1)
        let clip = home.appending(path: "clip.wav")
        try AudioFiles.mix([normalized, normalized], start: 2, duration: 1, to: clip)
        let part = try AVAudioFile(forReading: clip)
        #expect(abs(Double(part.length) / 16_000 - 0.5) < 0.01)
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: part.processingFormat, frameCapacity: 5_000))
        try part.read(into: samples)
        let values = try #require(samples.floatChannelData?[0])
        #expect((0..<4_000).contains { abs(values[$0]) > 0.2 })
        let chunks = AudioFiles.ranges(duration: 1_209.25, maximum: 600)
        #expect(chunks == [0..<600, 600..<1200, 1200..<1209.25])
        let long = AudioFiles.ranges(duration: 1_809.25, maximum: 1_800, extended: true)
        #expect(long == [0..<900, 900..<1800, 1800..<1809.25])
        #expect(AudioFiles.ranges(duration: 0).isEmpty)
    }
}

extension MediaTests {
    @Test(arguments: AudioCompression.rates)
    func compressionRoundTrip(kbps: Int) async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: home, key: .init(size: .bits256))
        defer { try? FileManager.default.removeItem(at: home) }
        let note = Meeting(title: "Audio", origin: .imported)
        try vault.save(note)
        let source = vault.audio(.imported, for: note.id)
        let file = try AudioFiles.writableFile(source)
        let signal = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 160_013))
        signal.frameLength = signal.frameCapacity
        for i in 0..<Int(signal.frameLength) { signal.int16ChannelData?[0][i] = Int16(sin(Double(i) * 0.1) * 12000) }
        try file.write(from: signal)
        file.close()
        let keep = kbps == 48
        try await AudioCompression.archive(source, kbps: kbps, keepOriginal: keep)
        let compressed = source.deletingPathExtension().appendingPathExtension("m4a")
        #expect(vault.audio(.imported, for: note.id) == (keep ? source : compressed))
        #expect(try vault.load().meetings.first?.tracks == [.imported])
        #expect(try Data(contentsOf: compressed).count < 120_000)
        let clip = home.appending(path: "clip.wav")
        try AudioFiles.mix([compressed], start: 2, duration: AudioFiles.duration(compressed) - 2, to: clip)
        #expect(abs(try AudioFiles.duration(clip) - 8) < 0.1)
        if AudioCompression.lame != nil {
            let mp3 = try AudioCompression.mp3(clip, kbps: kbps)
            #expect(try Data(contentsOf: mp3).count < 90_000)
        }
        try vault.removeAudio(note.id)
        #expect(!FileManager.default.fileExists(atPath: compressed.path))
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }
}

extension MediaTests {
    @Test func failedOrCancelledCompressionKeepsSource() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try NotebookVault.makePrivate(home)
        defer { try? FileManager.default.removeItem(at: home) }
        let source = home.appending(path: "microphone.caf")
        let invalid = Data("invalid audio".utf8)
        try invalid.write(to: source)
        await #expect(throws: (any Error).self) {
            try await AudioCompression.archive(source, kbps: 32, keepOriginal: false)
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await AudioCompression.archive(source, kbps: 32, keepOriginal: false)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: source) == invalid)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == ["microphone.caf"])
    }
}
