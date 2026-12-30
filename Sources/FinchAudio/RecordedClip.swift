import AVFoundation
import Foundation
import os

/// A copy of one track's already-written, pause-adjusted PCM, never a device buffer.
public struct RecordedClip: Sendable {
    public let source: AudioSource
    public let start: Double
    public let duration: Double
    private let pcm: Data
    fileprivate var byteCount: Int { pcm.count }

    init(source: AudioSource, frame: Int64, pcm: Data) {
        self.source = source
        start = Double(frame) / 16_000
        duration = Double(pcm.count) / 32_000
        self.pcm = pcm
    }

    /// Split only on PCM frames. Slices share storage until WAV encoding.
    public func split(atFrame offset: Int) -> (RecordedClip, RecordedClip)? {
        guard offset > 0, offset < pcm.count / 2 else { return nil }
        let frame = Int64((start * 16_000).rounded())
        return (RecordedClip(source: source, frame: frame, pcm: pcm.prefix(offset * 2)),
                RecordedClip(source: source, frame: frame + Int64(offset), pcm: pcm.dropFirst(offset * 2)))
    }

    /// The recorder's only output format is 16 kHz, mono, signed PCM16 on arm64.
    public var wav: Data { Self.wav(pcm: pcm) }

    public static func wav(pcm: Data) -> Data {
        var file = Data(capacity: 44 + pcm.count)
        func write<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.littleEndian) { file.append(contentsOf: $0) }
        }
        file.append(contentsOf: "RIFF".utf8)
        write(UInt32(36 + pcm.count))
        file.append(contentsOf: "WAVEfmt ".utf8)
        write(UInt32(16))
        write(UInt16(1))
        write(UInt16(1))
        write(UInt32(16_000))
        write(UInt32(32_000))
        write(UInt16(2))
        write(UInt16(16))
        file.append(contentsOf: "data".utf8)
        write(UInt32(pcm.count))
        file.append(pcm)
        return file
    }
}

public enum ClipFailure: LocalizedError {
    case behind
    public var errorDescription: String? {
        String(localized: "Live audio requests fell behind. Your recording is safe. Transcribe the saved tracks to recover the rest.")
    }
}

public struct LiveClipQueue: Sendable {
    public let stream: AsyncThrowingStream<RecordedClip, Error>
    private let input: AsyncThrowingStream<RecordedClip, Error>.Continuation
    public let microphoneStream: AsyncThrowingStream<RecordedClip, Error>?
    private let microphoneInput: AsyncThrowingStream<RecordedClip, Error>.Continuation?
    private struct Backlog {
        var bytes = 0
        var overflow = false
    }
    private let backlog = OSAllocatedUnfairLock(initialState: Backlog())
    private let byteLimit: Int

    public init(separateMicrophone: Bool = false, byteLimit: Int = 80 * 1_024 * 1_024) {
        self.byteLimit = byteLimit
        let policy = AsyncThrowingStream<RecordedClip, Error>.Continuation.BufferingPolicy.bufferingOldest(8)
        (stream, input) = AsyncThrowingStream.makeStream(bufferingPolicy: policy)
        if separateMicrophone {
            (microphoneStream, microphoneInput) = AsyncThrowingStream.makeStream(bufferingPolicy: policy)
        } else {
            microphoneStream = nil
            microphoneInput = nil
        }
    }
    /// Return false on the first overflow so the recorder can revoke delivery
    /// immediately, without waiting for a network request to finish.
    @discardableResult public func send(_ clip: RecordedClip) -> Bool {
        let destination = clip.source == .microphone ? microphoneInput ?? input : input
        let overflow = backlog.withLock { state in
            guard !state.overflow else { return false }
            if clip.byteCount <= byteLimit - state.bytes {
                switch destination.yield(clip) {
                case .enqueued: state.bytes += clip.byteCount; return false
                case .terminated: return false
                case .dropped: break
                @unknown default: break
                }
            }
            state.overflow = true
            return true
        }
        if overflow {
            input.finish(throwing: ClipFailure.behind)
            microphoneInput?.finish(throwing: ClipFailure.behind)
        }
        return !overflow
    }

    /// AsyncThrowingStream drains its buffer before reporting finish(throwing:).
    /// Reject that backlog on both tracks before starting another upload.
    public func beginDelivery(_ clip: RecordedClip) throws {
        try backlog.withLock { state in
            guard !state.overflow else { throw ClipFailure.behind }
            state.bytes -= clip.byteCount
        }
    }
    public func finish() {
        input.finish()
        microphoneInput?.finish()
    }
}

/// Recorder-actor confined. Fixed model windows use the saved sample clock.
/// Callers without a model plan retain short, silence-aware caption clips.
/// The callback only queues data and never writes to the network.
final class ClipAccumulator {
    private let source: AudioSource
    private let send: @Sendable (RecordedClip) -> Void
    private var frame: Int64 = 0
    private var pcm = Data()
    private var hasSignal = false
    private var quietFrames = 0
    private let window: Int?

    init(source: AudioSource, seconds: Double? = nil, send: @escaping @Sendable (RecordedClip) -> Void) {
        self.source = source
        self.send = send
        window = seconds.flatMap { value in
            guard value.isFinite, value > 0 else { return nil }
            return Int(exactly: (max(1, value) * Double(TrackWriter.rate)).rounded())
        }
    }

    func append(_ buffer: AVAudioPCMBuffer, frame: Int64) {
        guard let samples = buffer.int16ChannelData?[0] else { return }
        if let window {
            var offset = 0
            while offset < Int(buffer.frameLength) {
                if pcm.isEmpty {
                    self.frame = frame + Int64(offset)
                    pcm.reserveCapacity(window * 2)
                }
                let count = min(window - pcm.count / 2, Int(buffer.frameLength) - offset)
                let start = samples.advanced(by: offset)
                hasSignal = hasSignal || UnsafeBufferPointer(start: start, count: count).contains { $0.magnitude >= 48 }
                pcm.append(UnsafeRawPointer(start).assumingMemoryBound(to: UInt8.self), count: count * 2)
                offset += count
                if pcm.count == window * 2 { flush() }
            }
            return
        }
        if pcm.isEmpty { self.frame = frame }
        let count = Int(buffer.frameLength)
        pcm.append(UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self), count: count * 2)
        let signal = UnsafeBufferPointer(start: samples, count: count).contains { $0.magnitude >= 48 }
        hasSignal = hasSignal || signal
        quietFrames = signal ? 0 : quietFrames + count
        if pcm.count >= 32_000 * 15 || (pcm.count >= 32_000 * 8 && quietFrames >= 9_600) { flush() }
    }

    func flush() {
        if hasSignal { send(RecordedClip(source: source, frame: frame, pcm: pcm)) }
        pcm = Data()
        quietFrames = 0
        hasSignal = false
    }
}
