import AVFoundation
import Foundation
import Testing
@testable import FinchEngine

struct SpeechEnhancementTests {
    private func fixture(_ folder: URL, varying: Bool) throws -> URL {
        try NotebookVault.makePrivate(folder)
        let url = folder.appending(path: "input.caf")
        let writer = try AudioFiles.writableFile(url)
        defer { writer.close() }
        let frame = try #require(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 16000))
        frame.frameLength = 16000
        let data = try #require(frame.int16ChannelData?[0])
        for sec in 0..<36 {
            let level: Double = varying && sec < 18 ? 0.024 : 0.32
            for i in 0..<16000 {
                let phase = Double(i) * Double.pi / 8000
                data[i] = Int16(30000 * level * (0.65 + 0.35 * sin(phase * 3)) * sin(phase * 220))
            }
            try writer.write(from: frame)
        }
        return url
    }

    @Test func makesAnIndependentTimeAlignedCopyOnlyWhenNeeded() async throws {
        for varying in [true, false] {
            let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let input = try fixture(root, varying: varying)
            let copy = root.appending(path: "input.enhanced.caf")
            let source = try Data(contentsOf: input)
            let result = try await SpeechEnhancement.process(input, to: copy, mode: .automatic)
            #expect(result.needsEnhancement == varying)
            #expect(FileManager.default.fileExists(atPath: copy.path) == varying)
            if !varying { _ = try await SpeechEnhancement.process(input, to: copy, mode: .always) }
            #expect(try AudioFiles.duration(copy) == 36)
            #expect(try Data(contentsOf: input) == source)
            let check = try await SpeechEnhancement.process(copy, to: input, mode: .off)
            if varying { #expect(check.range < result.range) }
            #expect(!check.needsEnhancement)
            await #expect(throws: CocoaError.self) {
                try await SpeechEnhancement.process(input, to: copy, mode: .always)
            }
        }
    }

    @Test func manualLocalAudioRegression() async throws {
        guard let file = ProcessInfo.processInfo.environment["VOXWING_LOCAL_AUDIO_FIXTURE"] else { return }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try NotebookVault.makePrivate(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appending(path: "track.caf")
        let copy = root.appending(path: "track.enhanced.caf")
        let seconds = try await AudioFiles.normalize(URL(fileURLWithPath: file), to: input)
        let raw = try await SpeechEnhancement.process(input, to: copy, mode: .automatic)
        print("Local input, seconds", seconds, raw)
        if raw.needsEnhancement {
            let output = try await SpeechEnhancement.process(copy, to: input, mode: .off)
            print("Local output", output)
            #expect(try AudioFiles.duration(copy) == seconds)
            #expect(output.range < raw.range)
            #expect(!output.needsEnhancement)
        }
    }
}
