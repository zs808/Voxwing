import Foundation

/// A conservative second view of the exact same 16 kHz mono interval.
/// No resampling, time cuts, persistent audio or replacement of the original.
struct VoiceSignal {
    typealias Condition = KnownVoice.RecordingCondition
    let condition: Condition
    private let power: [Float]
    private let floorPower: Float
    private let scale: Float
    private static let hop = 320

    init(_ pcm: [Float]) {
        var frames: [Float] = []
        var clipped = 0
        var peak: Float = 0
        for start in stride(from: 0, to: pcm.count, by: Self.hop) {
            let block = pcm[start..<min(start + Self.hop, pcm.count)]
            var sum: Float = 0
            for x in block {
                if abs(x) >= 0.995 { clipped += 1 }
                peak = max(peak, abs(x))
                sum += x * x
            }
            frames.append(sum / Float(block.count))
        }
        power = frames
        guard frames.count >= 5, peak > 0.0005, frames.allSatisfy(\.isFinite) else {
            condition = .unusable
            floorPower = 0
            scale = 1
            return
        }
        let sorted = frames.sorted()
        let low = sorted[sorted.count / 10], high = sorted[sorted.count * 9 / 10]
        floorPower = low
        scale = min(6, 0.93 / peak, max(0.5, 0.075 / sqrt(max(high, 1e-9))))
        // Sustained decays after a large level drop can include late reflections.
        // Don't claim to estimate room geometry or to separate simultaneous voices.
        var tails = 0
        for i in 4..<frames.count where frames[i-4] > high && frames[i] > 2 * low {
            if frames[i] < frames[i-4] * 0.18 && frames[i] < frames[i-2] { tails += 1 }
        }
        if clipped * 100 > pcm.count { condition = .clipped }
        else if high < 1e-7 { condition = .unusable }
        else if high < 0.0004 { condition = .quiet }
        else if low > high * 0.04 { condition = .background }
        else if tails * 100 >= frames.count * 3 { condition = .tail }
        else { condition = .balanced }
    }

    var reliable: Bool { condition != .unusable && condition != .clipped }

    func enhanced(_ pcm: [Float]) -> [Float]? {
        guard reliable, (pcm.count + Self.hop - 1) / Self.hop == power.count else { return nil }
        var output = pcm
        var gain = scale
        var tail: Float = 0
        var previous: Float = 0
        var highpass: Float = 0
        for (i, energy) in power.enumerated() {
            // 60 ms prediction delay. Bound noise and late-energy suppression
            // so weak consonants survive. Smooth gain across frame boundaries.
            if i >= 3 { tail = max(0.78 * tail, 0.06 * power[i-3]) }
            let noise = min(floorPower * 0.8, energy * 0.55)
            let residual = min(tail, energy * 0.40)
            let attenuation = sqrt(max(0.22, 1 - (noise + residual) / max(energy, 1e-10)))
            let target = scale * attenuation
            let lo = i * Self.hop, hi = min(pcm.count, lo + Self.hop)
            let step = (target - gain) / Float(hi - lo)
            for j in lo..<hi {
                gain += step
                highpass = pcm[j] - previous + 0.974 * highpass
                previous = pcm[j]
                output[j] = max(-0.97, min(0.97, highpass * gain))
            }
        }
        return output
    }
}

extension SpeakerRecognition {
    struct Probe {
        let original: Pair
        let enhanced: Pair?
        let condition: KnownVoice.RecordingCondition

        static func extract(_ audio: [Float], alternate: [Float]? = nil,
                            primary: TurnExtractor, verifier: TurnExtractor) throws -> Self? {
            func embed(_ pcm: [Float]) throws -> Pair? {
                try Task.checkCancellation()
                guard let a = primary.embedding(pcm) else { return nil }
                try Task.checkCancellation()
                guard let b = verifier.embedding(pcm) else { return nil }
                return Pair(first: a, second: b)
            }
            let signal = VoiceSignal(audio)
            guard let original = try embed(audio) else { return nil }
            var second: Pair?
            if signal.reliable {
                if let alternate, alternate.count == audio.count, alternate != audio, VoiceSignal(alternate).reliable {
                    second = try embed(alternate)
                } else if let processed = signal.enhanced(audio) {
                    second = try embed(processed)
                }
            }
            return Self(original: original, enhanced: second, condition: signal.condition)
        }
    }
}
