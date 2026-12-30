import AVFoundation
import Foundation
import FluidAudio
import VoiceRuntime

/// One extractor belongs to a single background analysis. Never load code
/// from the user-writable model directory.
public final class TurnExtractor {
    private var handle: OpaquePointer?
    private let root: URL
    private let verify: Bool
    private let backend: TurnBackend
    private var unavailable = Set<Int>()
    private(set) var lastBackend = TurnBackend.sherpa

    public init(verify: Bool = false, backend: TurnBackend = .sherpa) throws {
        self.verify = verify
        self.backend = backend != .sherpa && TurnBackend.accelerationInstalled ? backend : .sherpa
        let store = ModelStore()
        guard store.isInstalled(.turnReview, VoiceModel.turnReview.manifest) else {
            throw VoiceError.notInstalled(.turnReview)
        }
        self.root = store.directory(.turnReview)
        if self.backend == .sherpa { _ = try nativeHandle() }
    }
    deinit { if let handle { vw_close(handle) } }

    private func nativeHandle() throws -> OpaquePointer {
        if let handle { return handle }
        let manifest = VoiceModel.turnReview.manifest
        let directory = try ModelStore().verifiedDirectory(.turnReview, manifest)
        let model = directory.appending(path: manifest.files[verify ? 1 : 0].name)
        guard let ptr = vw_open(model.path) else { throw VoiceError.notInstalled(.turnReview) }
        handle = ptr
        return ptr
    }

    public func embedding(_ pcm: [Float]) -> [Float]? {
        guard (6400...192000).contains(pcm.count), pcm.allSatisfy(\.isFinite),
              pcm.contains(where: { abs($0) > 0.0005 }) else { return nil }
        if backend != .sherpa, pcm.count <= 160_000 {
            let frames = (pcm.count + 80) / 160 <= 400 ? 400 : 1000
            if !unavailable.contains(frames) {
                do {
                    let network = try TurnNetwork.load(root: root, verify: verify, frames: frames, backend: backend)
                    if let result = normalized(try network.embedding(pcm)) {
                        lastBackend = backend
                        return result
                    }
                } catch {
                    if Task.isCancelled { return nil }
                    unavailable.insert(frames)
                }
            }
        }
        lastBackend = .sherpa
        var vector = [Float](repeating: 0, count: 192)
        guard let handle = try? nativeHandle(), vw_extract(handle, pcm, Int32(pcm.count), &vector) == 1 else { return nil }
        return normalized(vector)
    }

    private func normalized(_ vector: [Float]) -> [Float]? {
        let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard length.isFinite, length > 0 else { return nil }
        return vector.map { $0 / length }
    }
}

public final class TurnAudio {
    private let file: AVAudioFile
    private let converter = AudioConverter()
    public init(_ url: URL) throws { file = try AVAudioFile(forReading: url) }

    public func read(_ range: Range<Double>, filling: Bool = false) throws -> [Float] {
        let rate = file.processingFormat.sampleRate
        let start = range.lowerBound
        let length = min(12, range.upperBound - start, Double(file.length) / rate - start)
        guard start.isFinite, start >= 0, length > 0, length * rate >= 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(length * rate)) else { return [] }
        file.framePosition = AVAudioFramePosition(start * rate)
        try file.read(into: buffer)
        // A seek into a packet can yield a short first read even for a
        // lossless CAF. Finish the excerpt before resampling so scoring
        // and audition hear the same end of the word.
        if filling, !buffer.format.isInterleaved, let dest = buffer.floatChannelData {
            while buffer.frameLength > 0, buffer.frameLength < buffer.frameCapacity {
                let remaining = buffer.frameCapacity - buffer.frameLength
                guard let tail = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: remaining),
                      let src = tail.floatChannelData else { break }
                try file.read(into: tail)
                guard tail.frameLength > 0 else { break }
                for channel in 0..<Int(buffer.format.channelCount) {
                    (dest[channel] + Int(buffer.frameLength)).update(from: src[channel], count: Int(tail.frameLength))
                }
                buffer.frameLength += tail.frameLength
            }
        }
        if rate == 16000, buffer.format.channelCount == 1, let channel = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return Array(try converter.resampleBuffer(buffer).prefix(192000))
    }
}
