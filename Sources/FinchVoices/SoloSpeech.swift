import CoreML
import Foundation

/// A local speaker number is valid for one window only. Look for continuity
/// within each view, never compare numbers across windows.
public final class SoloSpeech {
    private let model: MLModel
    private let input: MLMultiArray
    private static let width = 160_000

    public init() throws {
        let root = try ModelStore().verifiedDirectory(.speakers, VoiceModel.speakers.manifest)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: root.appending(path: "Segmentation.mlmodelc"), configuration: config)
        input = try MLMultiArray(shape: [3, 1, 160000], dataType: .float32)
    }

    // PCM covers the six seconds on either side of the midpoint, padded
    // with silence at the edges of the physical source.
    public func select(_ pcm: [Float], within range: Range<Double>) throws -> Range<Double>? {
        guard pcm.count == 192_000, input.strides.last?.intValue == 1 else { throw VoiceError.invalidAudio }
        return try autoreleasepool {
            let stride = input.strides[0].intValue
            pcm.withUnsafeBufferPointer { samples in
                let dest = input.dataPointer.assumingMemoryBound(to: Float.self)
                for i in 0..<3 {
                    (dest + i * stride).update(from: samples.baseAddress! + i * 16_000, count: Self.width)
                }
            }
            let request = try MLDictionaryFeatureProvider(dictionary: ["audio": input])
            let result = try model.prediction(from: request)
            guard let logits = result.featureValue(for: "log_probs")?.multiArrayValue,
                  logits.dataType == .float32, logits.shape.count == 3, logits.shape[0].intValue == 3,
                  (580...600).contains(logits.shape[1].intValue), (7...8).contains(logits.shape[2].intValue)
            else { throw VoiceError.invalidAudio }
            let strides = logits.strides.map(\.intValue)
            let base = logits.dataPointer.assumingMemoryBound(to: Float.self)
            let frames = logits.shape[1].intValue, classes = logits.shape[2].intValue
            var views: [[Int]] = []
            for w in 0..<3 {
                var labels: [Int] = []
                for frame in 0..<frames {
                    let scores = base + w * strides[0] + frame * strides[1]
                    var best = 0
                    for k in 1..<classes where scores[k * strides[2]] > scores[best * strides[2]] { best = k }
                    labels.append(best)
                }
                views.append(labels)
            }
            return Self.bestRange(views, within: range)
        }
    }

    static func bestRange(_ views: [[Int]], within range: Range<Double>) -> Range<Double>? {
        let span = range.upperBound - range.lowerBound
        guard (2.5...10.001).contains(span), views.count == 3 else { return nil }
        let mid = range.lowerBound + span / 2
        // Frame centres in the installed 16 kHz powerset model.
        func frame(_ t: Double, _ start: Double) -> Int {
            Int(ceil(((t - start) * 16_000 - 495) / 270))
        }
        for duration in stride(from: 4.0, through: 2.5, by: -0.25) where duration <= span {
            let slack = span - duration
            let steps = max(1, Int(ceil(slack / 0.06)))
            var best: (start: Double, ratio: Int, inset: Double)?
            candidate: for step in 0...steps {
                let a = range.lowerBound + slack * Double(step) / Double(steps)
                let b = a + duration
                var ratio = 100
                for (i, view) in views.enumerated() {
                    let start = mid - 6 + Double(i)
                    let lo = frame(a, start), hi = frame(b, start)
                    guard lo >= 0, hi <= view.count, hi > lo else { continue candidate }
                    var speaker = 0, quiet = 0, spoken = 0
                    for n in max(0, frame(a - 0.12, start))..<min(view.count, frame(b + 0.12, start)) {
                        let label = view[n]
                        if label != 0 {
                            guard (1...3).contains(label), speaker == 0 || speaker == label else { continue candidate }
                            speaker = label
                        }
                        guard n >= lo && n < hi else { continue }
                        if label == 0 {
                            quiet += 1
                            if quiet * 270 > 3200 { continue candidate }
                        } else { spoken += 1; quiet = 0 }
                    }
                    guard spoken * 10 >= (hi - lo) * 9 else { continue candidate }
                    ratio = min(ratio, Int((100 * Double(spoken) / Double(hi - lo)).rounded()))
                }
                let inset = min(a - range.lowerBound, range.upperBound - b)
                if let best, (best.ratio, best.inset) >= (ratio, inset) { continue }
                best = (a, ratio, inset)
            }
            if let best { return best.start..<(best.start + duration) }
        }
        return nil
    }
}
