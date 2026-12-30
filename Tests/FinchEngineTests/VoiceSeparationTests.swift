import Foundation
import Testing
@testable import FinchEngine

struct VoiceSeparationTests {
    typealias Pair = MeetingVoiceIndex.Pair
    typealias Logic = SpeakerRecognition.Separation

    private func vector(_ x: Float, _ y: Float = 0) -> Pair {
        let values: [Float] = [x, y, sqrt(max(0, 1 - x*x - y*y))]
        return Pair(first: values, second: values)
    }

    @Test func quietSignalIsLiftedWithoutMovingTheInterval() throws {
        let input = (0..<32_000).map { Float(sin(Double($0) * 0.1)) * 0.005 }
        let meter = VoiceSignal(input)
        #expect(meter.condition == .quiet)
        let output = try #require(meter.enhanced(input))
        #expect(output.count == input.count && output.allSatisfy { $0.isFinite && abs($0) < 1 })
        #expect(output.map(abs).max()! > 0.01)
        #expect(input.map(abs).max()! <= 0.005)
    }

    @Test func invalidAndClippedSignalsNeverVerify() {
        for input in [[Float](), [Float](repeating: 0, count: 32_000),
                      [Float](repeating: .nan, count: 16_000), [Float](repeating: 1, count: 16_000)] {
            #expect(VoiceSignal(input).enhanced(input) == nil)
        }
    }

    @Test func lateEnergyAndSteadyNoiseStayBounded() throws {
        var input = (0..<16_000).map { Float(sin(Double($0)*0.15)) * 0.05 }
        #expect(VoiceSignal(input).condition == .background)
        for i in input.indices {
            let frame = (i/320) % 10
            input[i] *= [2, 2, 1.9, 1.8, 1.7, 0.6, 0.4, 0.25, 0.1, 0][frame]
        }
        let result = try #require(VoiceSignal(input).enhanced(input))
        #expect(VoiceSignal(input).condition == .tail)
        #expect(result.allSatisfy { abs($0) <= 0.97 })
    }

    @Test func agreementRequiredEvenWhenOriginalIsStrong() {
        let a = vector(1), b = vector(0,1)
        let bank = SpeakerRecognition.Bank(directory: ["a":[a],"b":[b]])
        let line = Utterance(speaker: "", start: 0, end: 4, text: "", track: .microphone)
        var item = SpeakerRecognition.Reading(clip: .init(line: line, range: 0..<4), vector: a,
                                              quality: 90, strong: false, requiresVerification: true)
        #expect(bank.rank(item).winner == nil)
        item.verification = b
        #expect(bank.rank(item).winner == nil && bank.rank(item).conflict)
        item.verification = a
        #expect(bank.rank(item).winner == "a")
        item.verification = .init(first: a.first, second: b.second)
        #expect(bank.rank(item).winner == nil && bank.rank(item).conflict)
    }

    @Test func aCloseRivalTightensBothMarginsWithoutChangingAnUnrelatedPair() {
        let a = vector(1)
        let query = vector(0.61, 0.18)
        let rival = vector(0.5, 0.8660254)
        let close = ["a":[a], "b":[rival]]
        #expect(MeetingVoiceIndex.decision(query, bank: close, duration: 4, shortTurn: false).winner == "a")
        #expect(Logic.winner(query, bank: close, duration: 4, strong: false, sources: [:]) == nil)
        #expect(Logic.winner(query, bank: ["a":[a],"b":[vector(0,1)]], duration: 4,
                             strong: false, sources: [:]) == "a")
        #expect(Logic.winner(a, bank: close, duration: 4, strong: false, sources: [:]) == "a")
    }

    @Test func disagreementCannotTeachEvenIfNeitherRouteCanAssign() throws {
        let a = vector(1), b = vector(0,1)
        let person = SpeakerRecognition.Identity("One", contact: UUID())
        let other = SpeakerRecognition.Identity("Two", contact: UUID())
        let bank = SpeakerRecognition.Bank(directory: [person.id:[a],other.id:[b]],
                                            identities: [person.id:person,other.id:other])
        var meeting = Meeting(title: "Test", origin: .room)
        let line = Utterance(speaker: "", start: 0, end: 4, text: "test", track: .microphone)
        meeting.utterances = [line]
        let item = SpeakerRecognition.Reading(clip: .init(line: line, range: 0..<4),
            vector: vector(0.61,0.56), quality: 95, strong: false,
            verification: .init(first: a.first, second: b.second), requiresVerification: true)
        let (_, report) = try SpeakerRecognition.resolve(meeting, readings: [item], bank: bank, personal: nil,
                                                         answers: [:], missing: 0)
        let prompt = try #require(report.prompts.first)
        #expect(report.assigned == 0 && !prompt.canSample(person) && !prompt.canSample(other))
    }

    @Test func nearMissRequiresIndependentMeetingsAndAgreement() {
        let a = vector(1), b = vector(0,1)
        let first = UUID(), second = UUID(), recording = UUID()
        var bank = SpeakerRecognition.Bank(directory: ["b":[b]], local: ["a":[(first,a),(second,a)]])
        let line = Utterance(speaker: "", start: 0, end: 4, text: "", track: .microphone)
        let item = SpeakerRecognition.Reading(clip: .init(line: line, range: 0..<4),
            vector: vector(0.62,0.505), quality: 90, strong: false, verification: vector(0.64,0.48),
            requiresVerification: true)
        bank.sourceIDs = [first:recording,second:recording]
        #expect(bank.rank(item).winner == nil)
        bank.sourceIDs[second] = UUID()
        #expect(bank.rank(item).winner == "a" && bank.rank(item).corroborated)
        var changed = item
        changed.verification = vector(0.45,0.71)
        #expect(bank.rank(changed).winner == nil)
        let brief = SpeakerRecognition.Reading(clip: item.clip, vector: item.vector, quality: 90,
            strong: true, verification: item.verification, requiresVerification: true)
        #expect(bank.rank(brief).winner == nil)
        bank.overlaps[first] = [line.id]
        #expect(bank.rank(item).winner == nil)
    }

    @Test func differentSamplesCannotSupplyHalfOfEachVote() {
        let q = vector(1)
        let x = Pair(first: vector(0.95).first, second: vector(0.38).second)
        let y = Pair(first: vector(0.39).first, second: vector(0.91).second)
        let refs = ["a":[x,y,x,y], "b":[vector(0)]]
        let recordings = ["a":[UUID():[x,y],UUID():[x,y]]]
        #expect(Logic.corroborated(q, q, bank: refs, recordings: recordings, cache: .init()) == nil)
    }

    @Test func aJoinedExcerptCountsForItsPhysicalRecordingOnly() throws {
        var a = Meeting(title: "A", origin: .room), b = Meeting(title: "B", origin: .room)
        a.tracks = [.microphone]
        b.tracks = [.microphone]
        a.duration = 12
        b.duration = 12
        b.startedAt = a.startedAt.addingTimeInterval(20)
        let joined = try RecordingEdit.join([a,b], title: "Joined", fill: false)
        let edit = try #require(joined.recordingEdit)
        let ref = KnownVoice.Evidence(source: joined.id, line: UUID(), track: .microphone,
                                      start: 1, seconds: 4, enhanced: false)
        #expect(Logic.originalSource(ref, timelines: [joined.id:edit]) == a.id)
        let seam = KnownVoice.Evidence(source: joined.id, line: UUID(), track: .microphone,
                                       start: 11, seconds: 4, enhanced: false)
        #expect(Logic.originalSource(seam, timelines: [joined.id:edit]) == nil)
    }

    @Test func isolatedSampleCannotCarryAnIdentity() {
        let a = vector(1), b = vector(0.39,0.92)
        let bank = ["a":[a,b,b]]
        #expect(MeetingVoiceIndex.decision(a, bank: bank, duration: 4, shortTurn: false).winner == "a")
        #expect(Logic.winner(a, bank: bank, duration: 4, strong: false, sources: [:]) == nil)
    }

    @Test func inconsistentSampleIsFlaggedWithoutRewritingTheDirectory() throws {
        var contact = KnownVoice(name: "Example", vector: [1,0])
        for i in 0..<3 {
            if i > 0 { contact.appendSample([Float(i), 1]) }
            var ref = KnownVoice.Evidence(source: UUID(), line: UUID(), track: .microphone,
                                           start: 0, seconds: 4, enhanced: false)
            var v = [Float](repeating: 0, count: 192)
            v[i < 2 ? 0 : 1] = 1
            ref.primary = v
            ref.verifier = v
            contact.attach(ref, at: i)
        }
        let before = contact
        #expect(VoiceQuality.anomalies(contact, in: [contact]) == [2])
        #expect(contact == before)
        let old = try JSONEncoder().encode(contact)
        let decoded = try JSONDecoder().decode(KnownVoice.self, from: old)
        #expect(decoded.evidence?[0]?.condition == nil)
        contact.evidence?[1]?.condition = .quiet
        contact.removeSamples([0])
        #expect(contact.evidence?[0]?.condition == .quiet)
    }
}
