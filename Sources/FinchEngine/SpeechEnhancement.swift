import AVFoundation
import Foundation

/// A lightweight mono meter for the normalized, closed 16 kHz tracks in the vault.
/// Speech activity is estimated from 20 ms energy, modulation and crossing rate.
/// This is an enhancement decision, not a calibrated speech detector.
public struct SpeechQuality: Codable, Equatable, Sendable {
    public let range: Double
    public let voiceWindows: Int
    public let quietWindows: Int
    public var quietFraction: Double { Double(quietWindows) / Double(max(1, voiceWindows)) }
    public var needsEnhancement: Bool { voiceWindows >= 5 && range >= 12 && quietFraction >= 0.10 }
}

public enum SpeechEnhancement {
    public enum Mode: String, Sendable, Codable, CaseIterable { case off, automatic, always }
    private static let hop = 1600

    private struct Filter {
        let b0, b1, b2, a1, a2: Double
        var z1 = 0.0, z2 = 0.0
        mutating func apply(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    private struct Block {
        var energy: Double
        var peak: Double
        var active: Int
        var level: Double { loudness(energy) }
    }

    private static func loudness(_ power: Double) -> Double {
        -0.691 + 10 * log10(max(power, 1e-14))
    }

    private static func measure(_ file: AVAudioFile) throws -> [Block] {
        guard file.length > 0, file.processingFormat.sampleRate == AudioFiles.rate,
              file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(hop)),
              let samples = buffer.floatChannelData?[0] else { throw AudioFiles.Failure.format }
        // BS.1770 K-weighting biquads at the vault's fixed sampling rate.
        var shelf = Filter(b0: 1.44329522, b1: -1.83157538, b2: 0.68165876, a1: -1.10153377, a2: 0.39491237)
        var roll = Filter(b0: 1, b1: -2, b2: 1, a1: -1.97028953, a2: 0.97051049)
        var frames: [Block] = []
        var previous = 0.0
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: UInt32(hop))
            let count = Int(buffer.frameLength)
            guard count > 0 else { throw AudioFiles.Failure.conversion }
            var energy = 0.0, peak = 0.0, active = 0
            for start in stride(from: 0, to: count, by: 320) {
                var sum = 0.0, crossings = 0
                let end = min(start + 320, count)
                for index in start..<end {
                    let x = Double(samples[index])
                    let y = roll.apply(shelf.apply(x))
                    if (previous < 0) != (x < 0) { crossings += 1 }
                    previous = x
                    peak = max(peak, abs(x))
                    sum += y * y
                }
                energy += sum
                if sum > 0.000006 * Double(end - start), (2...136).contains(crossings) { active += 1 }
            }
            frames.append(Block(energy: energy / Double(count), peak: peak, active: active))
        }
        return frames
    }

    private static func quality(_ blocks: [Block]) -> SpeechQuality {
        var powers: [Double] = []
        var voice = 0, quiet = 0
        // Overlapping 3 s windows, 100 ms stride. Count quiet speech only on disjoint windows.
        for end in 30..<(max(30, blocks.count + 1)) {
            let window = blocks[(end - 30)..<end]
            let energy = window.reduce(0) { $0 + $1.energy } / 30
            if loudness(energy) >= -70 { powers.append(energy) }
            if end.isMultiple(of: 30), window.reduce(0, { $0 + $1.active }) >= 75,
               let high = window.map(\.energy).max(), let low = window.map(\.energy).min(),
               high > low * 2 {
                voice += 1
                if loudness(energy) < -30 { quiet += 1 }
            }
        }
        let threshold = powers.reduce(0, +) / Double(max(1, powers.count)) * 0.01
        let gated = powers.filter { $0 >= threshold }.sorted()
        func percentile(_ fraction: Double) -> Double {
            gated.isEmpty ? 0 : loudness(gated[Int((Double(gated.count - 1) * fraction).rounded())])
        }
        return SpeechQuality(range: percentile(0.95) - percentile(0.10), voiceWindows: voice, quietWindows: quiet)
    }

    // Look ahead across a phrase so brief gaps never drive gain towards the ceiling.
    private static func gains(_ blocks: [Block]) -> [Double] {
        let raw: [Double] = blocks.indices.map { i in
            let window = blocks[max(i - 6, 0)...min(i + 6, blocks.count - 1)]
            let level = loudness(window.reduce(0) { $0 + $1.energy } / Double(window.count))
            let activity = Double(window.reduce(0) { $0 + $1.active }) / Double(window.count * 5)
            let gate = min(1, max(0, (level + 48) / 10)) * min(1, activity * 1.8)
            let gain = min(17, max(-12, (-18 - level) * 0.77))
            let shaped = min(0, gain) + max(0, gain) * gate - 4 * (1 - gate)
            return min(shaped, -3.6 - 20 * log10(max(blocks[i].peak, 0.0001)))
        }
        return raw.indices.map { i in
            func value(_ offset: Int) -> Double { raw[min(max(i + offset, 0), raw.count - 1)] }
            let smooth = (value(-2) + 2 * value(-1) + 3 * value(0) + 2 * value(1) + value(2)) / 9
            return pow(10, min(smooth, value(0), value(1), value(-1) + 2) / 20)
        }
    }

    private static func render(_ source: AVAudioFile, to url: URL, gains: [Double]) throws {
        let format = source.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(hop)),
              let x = buffer.floatChannelData?[0] else { throw AudioFiles.Failure.format }
        let sink = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1,
            AVSampleRateKey: AudioFiles.rate, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
        defer { sink.close() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var highpass = Filter(b0: 0.97938631, b1: -1.95877262, b2: 0.97938631, a1: -1.95834778, a2: 0.95919746)
        var lowMid = Filter(b0: 0.98886938, b1: -1.85201798, b2: 0.87880932, a1: -1.85201798, a2: 0.86767870)
        var presence = Filter(b0: 1.11466713, b1: -0.70161728, b2: 0.22814475, a1: -0.70161728, a2: 0.34281188)
        source.framePosition = 0
        var gain = gains[0]
        for next in gains {
            try Task.checkCancellation()
            try source.read(into: buffer, frameCount: UInt32(hop))
            guard buffer.frameLength > 0 else { throw AudioFiles.Failure.conversion }
            let step = (next - gain) / Double(buffer.frameLength)
            for i in 0..<Int(buffer.frameLength) {
                gain += step
                let sample = presence.apply(lowMid.apply(highpass.apply(Double(x[i])))) * gain
                let magnitude = abs(sample)
                let limited = magnitude <= 0.58 ? magnitude : 0.58 + 0.16 * tanh((magnitude - 0.58) / 0.16)
                x[i] = Float(sample < 0 ? -limited : limited)
            }
            try sink.write(from: buffer)
        }
    }

    /// Never overwrite the original. The private sibling becomes visible only after validation.
    @concurrent public static func process(_ source: URL, to target: URL, mode: Mode) async throws -> SpeechQuality {
        try Task.checkCancellation()
        let input = try AVAudioFile(forReading: source)
        let blocks = try measure(input)
        let report = quality(blocks)
        guard mode == .always || (mode == .automatic && report.needsEnhancement) else { return report }
        let fm = FileManager.default
        let scratch = target.deletingPathExtension().appendingPathExtension("partial.caf")
        guard target.pathExtension == "caf", !fm.fileExists(atPath: target.path),
              !fm.fileExists(atPath: scratch.path) else { throw CocoaError(.fileWriteFileExists) }
        defer { try? fm.removeItem(at: scratch) }
        try render(input, to: scratch, gains: gains(blocks))
        try Task.checkCancellation()
        guard try AVAudioFile(forReading: scratch).length == input.length else { throw AudioFiles.Failure.conversion }
        try fm.moveItem(at: scratch, to: target)
        return report
    }
}
