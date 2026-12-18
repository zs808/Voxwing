import Foundation
import Testing
import FinchVoices
@testable import FinchEngine

struct VoiceReviewTests {
    private func clip(_ meeting: UUID) -> KnownVoice.Evidence {
        var evidence = KnownVoice.Evidence(source: meeting, line: UUID(), track: .microphone,
                                           start: 2, seconds: 5, enhanced: false)
        evidence.primary = Array(repeating: 0.01, count: 192)
        evidence.verifier = evidence.primary
        return evidence
    }

    @Test func independentSamplesAndOtherMeetingsImproveCoverage() throws {
        var a = KnownVoice(name: "A", vector: [1,0,0])
        let b = KnownVoice(name: "B", vector: [0,0,1])
        let session = UUID()
        a.attach(clip(session), at: 0)
        let single = VoiceQuality.assess(a, in: [a, b])
        a.additionalSamples = [[0.96,0.3,0], [0.96,-0.3,0], [1,0,0]]
        a.attach(clip(session), at: 1)
        a.attach(clip(session), at: 2)
        a.attach(clip(UUID()), at: 3)
        let one = VoiceQuality.assess(a, in: [a,b])
        #expect(one.distinct == 3 && one.meetings == 1 && single.score < one.score)
        a.attach(clip(UUID()), at: 2)
        let two = VoiceQuality.assess(a, in: [a,b])
        #expect(two.score == 100 && !two.needsReview && two.score > one.score)
        a.appendSample(b.vector)
        #expect(VoiceQuality.assess(a, in: [a,b]).needsReview)
    }

    @Test func originalAnchorAndReferenceSurviveCleanupAndSerialization() throws {
        var a = KnownVoice(name: "A", vector: [1,0])
        let legacy = try JSONDecoder().decode(KnownVoice.self, from: JSONEncoder().encode(a))
        #expect(legacy.evidence == nil && !legacy.hasReviewAudio)
        a.additionalSamples = [[0.9,0.1],[0.9,-0.1]]
        var sample = KnownVoice.Correction(source: UUID(), lines: [UUID()], vector: [0.8,0.1])
        sample.evidence = clip(sample.source)
        a.corrections = [sample]
        #expect(!a.hasReviewAudio)
        let evidence = clip(UUID())
        a.attach(evidence, at: 2)
        a.referenceMP3 = Data([1])
        a.referenceSample = 2
        a = try JSONDecoder().decode(KnownVoice.self, from: JSONEncoder().encode(a))
        a.removeSamples([0])
        #expect(a.samples.count == 2 && a.referenceSample == 1 && a.evidence?[1] == evidence)
        #expect(a.vector == [0.9,0.1] && a.referenceMP3 != nil)
        a.removeSamples([1])
        #expect(a.evidence == nil && a.referenceMP3 == nil && a.corrections == [sample])
        a.removeSamples([0])
        #expect(a.samples.count == 1)
    }

    @Test func bothModelsNeedStrongEvidenceAgainstTheGroup() {
        let a = UUID(), b = UUID()
        let hit = TurnReview.Hit(id: a, score: 0.6, gap: 0.2)
        #expect(TurnReview.challenge(hit, duration: 1.5, against: b))
        #expect(!TurnReview.challenge(hit, duration: 1.49, against: b))
        #expect(!TurnReview.challenge(hit, duration: 4, against: a))
        #expect(!TurnReview.challenge(.init(id: a, score: 0.9, gap: 0.06), duration: 5, against: b))
        #expect(!TurnReview.agrees(hit, TurnReview.Hit(id: b, score: 0.8, gap: 0.4)))
        #expect(!TurnReview.agrees(hit, TurnReview.Hit(id: a, score: 0.37, gap: 0.4)))
        #expect(!TurnReview.agrees(hit, TurnReview.Hit(id: a, score: 0.8, gap: 0.09)))
        #expect(TurnReview.agrees(hit, TurnReview.Hit(id: a, score: 0.8, gap: 0.4)))
        #expect(TurnReview.representative([(1,[a:0.8])]) == nil)
        #expect(TurnReview.representative([(4,[a:0.8,b:0.75])]) == nil)
    }

    @Test func reviewUsesSoloIntervalsAndOnlyConfirmedExample() throws {
        var note = Meeting(title: "", origin: .room)
        let p = note.addSpeaker(name: "A")
        let q = note.addSpeaker()
        note.utterances = [
            Utterance(speaker: p, start: 0, end: 12, text: "sample", track: .microphone),
            Utterance(speaker: p, start: 12, end: 16, text: "other", track: .microphone, edited: true),
            Utterance(speaker: q, start: 16, end: 20, text: "overlap", track: .microphone, overlap: true),
            Utterance(speaker: p, start: 19, end: 23, text: "end", track: .microphone)
        ]
        let clip = try #require(EnrollmentClip.example(in: note, speaker: p))
        #expect(clip.id == note.utterances[0].id && clip.range == 0..<10)
        let probes = TurnReview.probes(note, track: .microphone)
        #expect(probes.map(\.line.id) == [note.utterances[0].id,note.utterances[3].id])
        #expect(probes.last!.range.lowerBound > 20)
        note.utterances[1].start = 9
        #expect(EnrollmentClip.example(in: note, speaker: p) == nil)
    }

    @Test func qualityDemotesQuietOrPreviouslySavedClips() {
        let pcm = [Float](repeating: 0.04, count: 80000)
        let source = UUID()
        let item = clip(source)
        var person = KnownVoice(name: "A", vector: [0.2])
        person.attach(item, at: 0)
        func rank(_ samples: [Float], _ id: UUID) -> VoiceQuality.Rank {
            VoiceQuality.rank(samples, embedding: nil, contact: person, directory: [person], source: source, line: id)
        }
        let clear = rank(pcm, UUID())
        let repeated = rank(pcm, item.line)
        let quiet = rank(Array(repeating: 0, count: pcm.count), UUID())
        #expect(repeated.duplicate && quiet.issue && clear.score > repeated.score && clear.score > quiet.score)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil))
    func nativeSpeakerEngines() throws {
        let probe = (0..<64000).map { Float(sin(Double($0) * 0.06) * 0.25) }
        for verify in [false, true] {
            let engine = try TurnExtractor(verify: verify)
            let a = try #require(engine.embedding(probe))
            #expect(a.count == 192)
            #expect(abs(a.reduce(0) { $0 + $1 * $1 } - 1) < 0.001)
            #expect(engine.embedding([Float](repeating: 0, count: 16000)) == nil)
        }
    }
}
