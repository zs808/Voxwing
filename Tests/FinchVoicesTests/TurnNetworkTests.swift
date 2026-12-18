import Foundation
import Testing
@testable import FinchVoices

struct TurnNetworkTests {
    private func speechLike(_ count: Int) -> [Float] {
        var seed: UInt64 = 321
        return (0..<count).map { i in
            seed = seed &* 6364136223846793005 &+ 1
            let t = Double(i) / 16000
            let tone = sin(2 * .pi * (110 + 25 * t) * t) * 0.2
            return Float(tone + (Double(seed >> 48) / 65536 - 0.5) * 0.03)
        }
    }

    @Test func featuresExcludeRightPaddingAndUseReflectedEdges() throws {
        let input = speechLike(24191)
        var features = [Float](repeating: 0, count: 80 * 400)
        let frames = features.withUnsafeMutableBufferPointer { out in
            VoiceFilterbank.fill(input, stride: 400, output: out.baseAddress!)
        }
        let n = try #require(frames)
        #expect(n == 151)
        for i in 0..<80 {
            let band = features[(i * 400)..<((i + 1) * 400)]
            #expect(abs(band.prefix(n).reduce(0,+) / Float(n)) < 0.0001)
            #expect(band.dropFirst(n).allSatisfy { $0 == 0 })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil &&
                       TurnBackend.accelerationInstalled))
    func localAccelerationPreservesVoiceCoordinatesAndFallsBackForLongInput() throws {
        for verify in [false, true] {
            let native = try TurnExtractor(verify: verify)
            let clips = [speechLike(24000), speechLike(64000), speechLike(64400), speechLike(160000)]
            let reference = try clips.map { try #require(native.embedding($0)) }
            for backend in [TurnBackend.neuralEngine, .gpu, .cpu] {
                let engine = try TurnExtractor(verify: verify, backend: backend)
                for (clip, original) in zip(clips, reference) {
                    let result = try #require(engine.embedding(clip))
                    #expect(engine.lastBackend == backend)
                    #expect(result.count == 192)
                    let similarity = zip(result, original).reduce(Float.zero) { $0 + $1.0 * $1.1 }
                    #expect(similarity > 0.97)
                }
                #expect(engine.embedding([Float](repeating: 0, count: 24000)) == nil)
                let long = try #require(engine.embedding(speechLike(161600)))
                #expect(long.count == 192 && engine.lastBackend == .sherpa)
            }
        }
    }
}
