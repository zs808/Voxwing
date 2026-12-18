import AVFoundation
import Foundation
import FluidAudio
import VoiceRuntime

/// One extractor belongs to a single background analysis. Never load code
/// from the user-writable model directory.
public final class TurnExtractor {
    private let handle: OpaquePointer
    public init(verify: Bool = false) throws {
        let manifest = VoiceModel.turnReview.manifest
        let location = try ModelStore().verifiedDirectory(.turnReview, manifest)
        let model = location.appending(path: manifest.files[verify ? 1 : 0].name)
        guard let ptr = vw_open(model.path) else { throw VoiceError.notInstalled(.turnReview) }
        handle = ptr
    }
    deinit { vw_close(handle) }

    public func embedding(_ pcm: [Float]) -> [Float]? {
        guard (6400...192000).contains(pcm.count), pcm.allSatisfy(\.isFinite),
              pcm.contains(where: { abs($0) > 0.0005 }) else { return nil }
        var vector = [Float](repeating: 0, count: 192)
        guard vw_extract(handle, pcm, Int32(pcm.count), &vector) == 1 else { return nil }
        let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard length.isFinite, length > 0 else { return nil }
        return vector.map { $0 / length }
    }
}

public final class TurnAudio {
    private let file: AVAudioFile
    private let converter = AudioConverter()
    public init(_ url: URL) throws { file = try AVAudioFile(forReading: url) }

    public func read(_ range: Range<Double>) throws -> [Float] {
        let rate = file.processingFormat.sampleRate
        let start = range.lowerBound
        let length = min(12, range.upperBound - start, Double(file.length) / rate - start)
        guard start.isFinite, start >= 0, length > 0, length * rate >= 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(length * rate)) else { return [] }
        file.framePosition = AVAudioFramePosition(start * rate)
        try file.read(into: buffer)
        if rate == 16000, buffer.format.channelCount == 1, let channel = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return Array(try converter.resampleBuffer(buffer).prefix(192000))
    }
}
