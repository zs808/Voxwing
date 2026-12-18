import Accelerate
import Foundation

/// Matches the 16 kHz Kaldi front end used by the two sherpa speaker models.
/// All mutable FFT buffers belong to one call. Samples remain in memory.
enum VoiceFilterbank {
    private static let window: [Float] = (0..<400).map { i in
        Float(pow(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / 399), 0.85))
    }
    private struct Filter: Sendable {
        let start: Int
        let weights: [Float]
    }
    private static let filters: [Filter] = {
        func mel(_ hz: Float) -> Float { 1127 * log1pf(hz / 700) }
        let low = mel(20)
        let step = (mel(7600) - low) / 81
        let spectrum = (0..<256).map { mel(Float($0) * 31.25) }
        return (0..<80).map { band in
            let left = low + Float(band) * step
            let center = low + Float(band + 1) * step
            let right = low + Float(band + 2) * step
            let indices = spectrum.indices.filter { spectrum[$0] > left && spectrum[$0] < right }
            let weights = indices.map { i in
                let m = spectrum[i]
                return m <= center ? (m - left) / (center - left) : (right - m) / (right - center)
            }
            return Filter(start: indices.first ?? 0, weights: weights)
        }
    }()

    /// Caller supplies zero-filled, channel-major storage with 80 rows.
    static func fill(_ samples: [Float], stride: Int, output: UnsafeMutablePointer<Float>) -> Int? {
        let count = (samples.count + 80) / 160
        guard samples.count >= 6400, count <= stride, let fft = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fft) }
        var real = [Float](repeating: 0, count: 512)
        var imag = real
        var power = [Float](repeating: 0, count: 256)
        var sums = [Float](repeating: 0, count: 80)
        let filters = Self.filters
        let window = Self.window
        for frame in 0..<count {
            let origin = frame * 160 - 120
            var mean: Float = 0
            for i in 0..<400 {
                let j = origin + i
                let index = j < 0 ? -j - 1 : (j >= samples.count ? samples.count * 2 - j - 1 : j)
                real[i] = samples[index]
                mean += real[i]
            }
            mean /= 400
            var previous = real[0] - mean
            for i in 0..<400 {
                let value = real[i] - mean
                real[i] = (value - 0.97 * previous) * window[i]
                previous = value
            }
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { im in
                    guard let rp = r.baseAddress, let ip = im.baseAddress else { return }
                    vDSP_vclr(rp + 400, 1, 112)
                    vDSP_vclr(ip, 1, 512)
                    var split = DSPSplitComplex(realp: rp, imagp: ip)
                    vDSP_fft_zip(fft, &split, 1, 9, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, 256)
                }
            }
            for (b, filter) in filters.enumerated() {
                var value: Float = 0
                for k in filter.weights.indices { value += power[filter.start + k] * filter.weights[k] }
                let energy = logf(max(value, Float.ulpOfOne))
                sums[b] += energy
                output[b * stride + frame] = energy
            }
        }
        for b in 0..<80 {
            var offset = -sums[b] / Float(count)
            let start = output + b * stride
            vDSP_vsadd(start, 1, &offset, start, 1, vDSP_Length(count))
        }
        return count
    }
}
