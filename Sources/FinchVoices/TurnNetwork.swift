import CoreML
import Foundation

public enum TurnBackend: String, Codable, Sendable, CaseIterable {
    case neuralEngine, gpu, cpu, sherpa

    public static var accelerationInstalled: Bool {
        let root = ModelStore().directory(.turnReview)
        return [false, true].allSatisfy { verifier in
            [400, 1000].allSatisfy { frames in
                let pkg = TurnNetwork.package(in: root, verify: verifier, frames: frames)
                return TurnNetwork.assets(verify: verifier, frames: frames).allSatisfy { asset in
                    let attrs = try? FileManager.default.attributesOfItem(atPath: pkg.appending(path: asset.name).path)
                    return attrs?[.type] as? FileAttributeType == .typeRegular &&
                        (attrs?[.size] as? NSNumber)?.int64Value == asset.size
                }
            }
        }
    }

    fileprivate var units: MLComputeUnits {
        switch self {
        case .neuralEngine: .cpuAndNeuralEngine
        case .gpu: .cpuAndGPU
        case .cpu, .sherpa: .cpuOnly
        }
    }
}

/// Cache at most one four-model working set. Compilation, verification and
/// prediction only run on the background workers that already review turns.
final class TurnNetwork: @unchecked Sendable {
    private final class Cache: @unchecked Sendable {
        let objects = NSCache<NSString, TurnNetwork>()
        let lock = NSLock()
        init() { objects.countLimit = 4 }
    }
    private static let cache = Cache()
    private let predictionLock = NSLock()
    private let model: MLModel
    private let verify: Bool
    private let frames: Int

    static func package(in root: URL, verify: Bool, frames: Int) -> URL {
        let prefix = verify ? "eresconv" : "cam"
        return root.appending(path: "CoreML-v1/\(prefix)_mask\(frames).mlpackage", directoryHint: .isDirectory)
    }

    static func load(root: URL, verify: Bool, frames: Int, backend: TurnBackend) throws -> TurnNetwork {
        let url = package(in: root, verify: verify, frames: frames)
        let key = (url.path + "/" + backend.rawValue) as NSString
        return try cache.lock.withLock {
            if let cached = cache.objects.object(forKey: key) { return cached }
            try Task.checkCancellation()
            let loaded = try TurnNetwork(url: url, verify: verify, frames: frames, backend: backend)
            cache.objects.setObject(loaded, forKey: key)
            return loaded
        }
    }

    private init(url: URL, verify: Bool, frames: Int, backend: TurnBackend) throws {
        self.frames = frames
        self.verify = verify
        let store = ModelStore()
        for file in Self.assets(verify: verify, frames: frames) {
            let target = url.appending(path: file.name)
            guard target.resolvingSymlinksInPath().standardizedFileURL.path == target.standardizedFileURL.path,
                  try FileManager.default.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeRegular
            else { throw VoiceError.unsafeDirectory }
            try store.verify(target, as: file, for: .turnReview)
        }
        let compiled = try MLModel.compileModel(at: url)
        defer { try? FileManager.default.removeItem(at: compiled) }
        let config = MLModelConfiguration()
        config.computeUnits = backend.units
        model = try MLModel(contentsOf: compiled, configuration: config)
    }

    fileprivate static func assets(verify: Bool, frames: Int) -> [ModelFile] {
        let graph = "Data/com.apple.CoreML/model.mlmodel"
        let weights = "Data/com.apple.CoreML/weights/weight.bin"
        let spec: ModelFile
        switch (verify, frames) {
        case (false, 400): spec = ModelFile(graph, 597034, "bdac24fa100ea86fe18c2ac1f8cb0d1dbbc9dbc1e6aa0a44e0b8866181571f85")
        case (false, _): spec = ModelFile(graph, 713243, "0575cb3d7aabea8810478e753dc53dafdb973bca002173bcd21698eb61a5b456")
        case (true, 400): spec = ModelFile(graph, 192836, "8bc3e825251ebfe6723f3ce7bffe7d64b50da8f15f743d2e094390d664033755")
        case (true, _): spec = ModelFile(graph, 192983, "dcbf72af98084a0e3775f071035793371925d99a19bb7d6e133a108fb9ab477e")
        }
        return [
            ModelFile("Manifest.json", 545, "eedc26ab64b541920874ef7dd50b09e6e4ee328aa88154a353d9c1c979385822"),
            spec,
            verify ? ModelFile(weights, 35691008, "ceaef7b47c82356e5a2e73a75abf4687b7495dc02605733845d967cc578e76ff")
                : ModelFile(weights, 13854784, "aab8f2911b76a61dadb2847bad97ef86b62f4e82997421d0d472691f88943cf9"),
        ]
    }

    func embedding(_ samples: [Float]) throws -> [Float] {
        let x = try Self.tensor(rows: 80, width: frames)
        let valid = try Self.tensor(rows: 1, width: frames)
        let step = verify ? 8 : 2
        let width = frames / step
        let scale = try Self.tensor(rows: verify ? 2 : 3, width: width)
        let count = x.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ -> Int? in
            guard let ptr = buffer.baseAddress else { return nil }
            return VoiceFilterbank.fill(samples, stride: frames, output: ptr)
        }
        guard let count else { throw VoiceError.integrity(.turnReview) }
        valid.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            for i in 0..<count { buffer[i] = 1 }
        }
        // Exclude padding from the mean, unbiased variance and CAM++'s
        // 100-frame local context, including its last partial window.
        scale.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            let length = (count + step - 1) / step
            for i in 0..<length {
                buffer[i] = Float(width) / Float(length)
                buffer[width + i] = Float(width) / Float(length - 1)
                if !verify { buffer[2 * width + i] = 100 / Float(min(100, length - i / 100 * 100)) }
            }
        }
        let input = try MLDictionaryFeatureProvider(dictionary: ["x": x, "valid": valid, "scale": scale])
        return try predictionLock.withLock {
            let result = try model.prediction(from: input)
            guard let vector = result.featureValue(for: "embedding_out")?.multiArrayValue,
                  vector.count == 192 else { throw VoiceError.integrity(.turnReview) }
            return (0..<192).map { vector[$0].floatValue }
        }
    }

    private static func tensor(rows: Int, width: Int) throws -> MLMultiArray {
        let value = try MLMultiArray(shape: [1, 1, NSNumber(value: rows), NSNumber(value: width)], dataType: .float32)
        value.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            buffer.update(repeating: 0)
        }
        return value
    }
}
