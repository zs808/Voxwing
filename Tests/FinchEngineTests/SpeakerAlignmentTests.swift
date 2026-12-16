import Foundation
import Testing
@testable import FinchEngine

struct SpeakerAlignmentTests {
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
