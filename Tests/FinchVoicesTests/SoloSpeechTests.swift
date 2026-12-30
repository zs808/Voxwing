import Testing
@testable import FinchVoices

@Suite struct SoloSpeechTests {
    let views = (1...3).map { [Int](repeating: $0, count: 589) }

    @Test func speakerNumbersAreLocalToEachWindow() throws {
        let result = try #require(SoloSpeech.bestRange(views, within: 12..<18))
        #expect(abs(result.upperBound - result.lowerBound - 4) < 0.001)
        #expect(result.lowerBound >= 12 && result.upperBound <= 18)
        #expect(SoloSpeech.bestRange(views, within: 12..<14.49) == nil)
        #expect(SoloSpeech.bestRange(views, within: 12..<14.5) != nil)
    }

    @Test func skipAmbiguityInEvenOneView() {
        for label in [0, 2, 4, 5, 6] {
            var mixed = views
            for n in 340...367 { mixed[0][n] = label }
            #expect(SoloSpeech.bestRange(mixed, within: 12..<15.5) == nil)
        }
        var edge = views
        edge[1][217] = 5
        #expect(SoloSpeech.bestRange(edge, within: 0..<2.5) == nil)
    }
}
