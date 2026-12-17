import Foundation
import Testing
@testable import FinchEngine

struct SpeakerAlignmentTests {
    @Test func aHundredAndSixProvisionalLabelsAcrossTwentySevenClips() throws {
        var note = Meeting(title: "Joined", origin: .room)
        var turns: [VoiceTurn] = []
        for i in 0..<106 {
            let id = note.addSpeaker()
            let start = Double(i) * 5
            let voice = (i + i / 4) % 4
            note.speakers[i].suggestedName = "Unconfirmed \(voice)"
            note.speakers[i].voiceSuggestion = true
            note.utterances.append(Utterance(speaker: id, start: start, end: start + 4, text: "Turn \(i)",
                                             track: .microphone, modelClip: i / 4))
            turns.append(VoiceTurn(start: start, end: start + 4, speakerID: voice + 1))
        }
        let analysis = VoiceAnalysis(speakers: [], turns: turns)
        for legacy in [false, true] {
            var saved = note
            if legacy { for i in saved.utterances.indices { saved.utterances[i].modelClip = nil } }
            let original = saved
            let links = FileTranscriber.merges(in: saved, track: .microphone, analysis: analysis)
            #expect(links.count == 102)
            saved.applySpeakerMerges(links)
            #expect(saved.speakers.count == 4)
            #expect(saved.utterances.map(\.speaker) == turns.map { "p\($0.speakerID)" })
            #expect(saved.utterances.map(\.id) == original.utterances.map(\.id))
            #expect(saved.utterances.map(\.text) == original.utterances.map(\.text))
            saved.restoreTranscript()
            #expect(saved.utterances == original.utterances && saved.speakers == original.speakers)
        }
    }

    @Test func mixedJoinProtectsCallMicrophoneWithoutSkippingRoomAudio() throws {
        func part(_ i: Int, _ origin: MeetingOrigin) -> Meeting {
            var note = Meeting(title: "Part", origin: origin, startedAt: Date(timeIntervalSince1970: Double(i * 10)))
            note.duration = 10
            note.tracks = [.microphone]
            let id = note.addSpeaker()
            note.utterances = [Utterance(speaker: id, start: 0, end: 5, text: "Turn", track: .microphone, modelClip: 0)]
            return note
        }
        let analysis = VoiceAnalysis(speakers: [], turns: [VoiceTurn(start: 0, end: 30, speakerID: 1)])
        for order in [[MeetingOrigin.call, .room, .room], [.room, .room, .call]] {
            let parts = order.enumerated().map { part($0.offset, $0.element) }
            let joined = try RecordingEdit.join(parts, title: "Joined", fill: false)
            let saved = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(joined))
            #expect(saved.comparisonTracks == [.microphone])
            let links = FileTranscriber.merges(in: saved, track: .microphone, analysis: analysis)
            #expect(links == (order.first == .call ? ["p3": "p2"] : ["p2": "p1"]))
        }
    }

    @Test func localAliasesNeedIndependentEvidenceAndCannotEraseConflicts() {
        func vector(_ cosine: Float, _ sign: Float = 1) -> [Float] {
            [cosine, sign * (1 - cosine * cosine).squareRoot()] + Array(repeating: 0, count: 254)
        }
        let profile = VoiceProfile(id: UUID(), embedding: vector(1))
        var note = Meeting(title: "Voices", origin: .room)
        for i in 0..<2 {
            let id = note.addSpeaker()
            note.speakers[i].suggestedName = "Same display name"
            note.speakers[i].voiceSuggestion = true
            let start = Double(i * 10)
            note.utterances.append(Utterance(speaker: id, start: start, end: start + 4, text: "Test",
                                             track: .microphone, modelClip: i))
        }
        func links(_ a: [Float], _ b: [Float], _ profiles: [VoiceProfile], overlap: Bool = false) -> [String: String] {
            let analysis = VoiceAnalysis(speakers: [.init(id: 1, embedding: a), .init(id: 2, embedding: b)],
                turns: [.init(start: 0, end: overlap ? 11 : 4, speakerID: 1), .init(start: 10, end: 14, speakerID: 2)])
            return FileTranscriber.merges(in: note, track: .microphone, analysis: analysis, profiles: profiles)
        }
        #expect(links(vector(1), vector(1), []).isEmpty)
        #expect(links(vector(1), vector(0.7), [profile]).isEmpty)
        #expect(links(vector(0.8), vector(0.8, -1), [profile]).isEmpty)
        #expect(links(vector(1), vector(1), [profile, .init(id: UUID(), embedding: vector(1))]).isEmpty)
        #expect(links(vector(1), vector(1), [profile], overlap: true).isEmpty)
        #expect(links(vector(1), vector(0.96), [profile]) == ["p2": "p1"])
        note.utterances[1].modelClip = 0
        #expect(links(vector(1), vector(1), [profile]).isEmpty)
        note.utterances[1].modelClip = 1
        note.speakers[1].isNoise = true
        #expect(links(vector(1), vector(1), [profile]).isEmpty)
    }

    private let analysis = VoiceAnalysis(speakers: [], turns: [
        VoiceTurn(start: 0, end: 5, speakerID: 1), VoiceTurn(start: 5, end: 12, speakerID: 2),
        VoiceTurn(start: 30, end: 36, speakerID: 2), VoiceTurn(start: 36, end: 42, speakerID: 1)
    ])

    @Test func swappingClipLabelsAndAnOffBoundaryWordPreserveModelGroups() throws {
        let first = try AudioTranscript.decode(#"{"segments":[{"speaker":"A","start":0,"end":5,"text":"One"},{"speaker":"A","start":5,"end":5.4,"text":"Yes"},{"speaker":"B","start":6,"end":12,"text":"Two"}]}"#, range: 0..<30, clip: 0)
        let second = try AudioTranscript.decode(#"{"segments":[{"speaker":"A","start":0,"end":6,"text":"Three"},{"speaker":"B","start":6,"end":12,"text":"Four"}]}"#, range: 30..<60, clip: 1)
        let source = first + second
        let local = analysis.attribute(source.map { VoiceText(start: $0.start, end: $0.end, text: $0.text) })
        #expect(local.map(\.speakerID) == [1, 2, 2, 2, 1])
        let result = analysis.alignModelLines(source, attributed: local)
        #expect(result.map(\.speakerID) == [1, 1, 2, 2, 1])
        #expect(result.map(\.text) == source.map(\.text))
        #expect(result.map(\.start) == source.map(\.start))
        #expect(result.map(\.modelClip) == [0, 0, 0, 1, 1])
    }

    @Test func conflictOverlapInadequateSpeechAndRepeatedTimesStaySeparate() {
        let disputed = VoiceLine(start: 3, end: 7, text: "", speakerID: 11, modelClip: 0)
        let repeated = VoiceLine(start: 0, end: 2, text: "", speakerID: 12, modelClip: 0)
        let a = VoiceLine(start: 5, end: 8, text: "", speakerID: 13, modelClip: 0)
        let b = VoiceLine(start: 8, end: 12, text: "", speakerID: 14, modelClip: 0)
        let crowd = VoiceLine(start: 36, end: 42, text: "", speakerID: 15, overlap: true, modelClip: 1)
        #expect(analysis.speakerLinks([disputed, repeated, repeated, a, b, crowd]).isEmpty)
        let lines = analysis.alignModelLines([a, b], attributed: [a, b])
        #expect(lines.map(\.speakerID) == [-13, -14])
    }

    @Test func savedTranscriptCanBeAlignedAndRestoredWithoutChangingWordsOrCitations() throws {
        var note = Meeting(title: "Test", origin: .imported)
        for turn in analysis.turns {
            let code = note.addSpeaker()
            note.utterances.append(Utterance(speaker: code, start: turn.start, end: turn.end, text: "word", track: .imported))
        }
        let citation = note.utterances[3].id
        note.recap = Recap(overview: "[[p4]]", items: [.init(kind: .action, body: "Test", owner: "p4", citation: citation)])
        let legacy = try JSONEncoder().encode(note)
        #expect(!String(decoding: legacy, as: UTF8.self).contains("modelClip"))
        let original = try JSONDecoder().decode(Meeting.self, from: legacy)
        let links = FileTranscriber.merges(in: original, track: .imported, analysis: analysis)
        #expect(links == ["p4": "p1", "p3": "p2"])
        note.saveTranscriptRevision()
        for (source, target) in links { note.mergeSpeaker(source, into: target) }
        #expect(note.utterances.map(\.id) == original.utterances.map(\.id))
        #expect(note.utterances.map(\.text) == original.utterances.map(\.text))
        #expect(note.recap.items.first?.owner == "p1" && note.recap.items.first?.citation == citation)
        note.restoreTranscript()
        #expect(note.utterances == original.utterances && note.recap == original.recap)
        note.rename("p1", to: "Named")
        note.utterances[2].edited = true
        #expect(FileTranscriber.merges(in: note, track: .imported, analysis: analysis).isEmpty)
    }
}
