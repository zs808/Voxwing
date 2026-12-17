import Foundation
import Testing
@testable import VoxwingKit

struct RecordingEditTests {
    func sample(_ name: String, at second: Double) -> Meeting {
        var note = Meeting(title: name, origin: .room, startedAt: Date(timeIntervalSince1970: second))
        note.duration = 10
        note.tracks = [.microphone]
        note.notes = name
        let speaker = note.addSpeaker(name: name)
        let noise = note.addSpeaker()
        note.speakers[1].isNoise = true
        note.utterances = [
            Utterance(speaker: speaker, start: 1, end: 6, text: name, track: .microphone, edited: true),
            Utterance(speaker: noise, start: 7, end: 9, text: "...", track: .microphone)
        ]
        note.bookmarks = [Bookmark(time: 5, text: name)]
        return note
    }

    @Test func mergeUsesIndependentIdentitiesAndPreservesOriginals() throws {
        var a = sample("A", at: 0)
        a.state = .interrupted
        a.localOnly = true
        a.recap.overview = "original recap"
        let b = sample("B", at: 15)
        let result = try RecordingEdit.join([b, a], title: "Joined", fill: false)
        #expect(result.duration == 20 && result.localOnly && !result.shareWithAgents)
        #expect(result.utterances.map { result.label($0.speaker) }[2] == "B")
        #expect(result.utterances[2].edited && result.utterances[2].start == 11)
        #expect(result.noiseIDs.count == 2 && result.notes == "A\n\nB")
        #expect(result.bookmarks.last?.time == 15)
        #expect(result.recordingEdit?.pieces.last?.gap == 5)
        #expect(a.recap.overview == "original recap" && result.recap.isEmpty)
        let padded = try RecordingEdit.join([a, b], title: "Joined", fill: true)
        #expect(padded.duration == 25 && padded.utterances[2].start == 16)
        #expect(padded.recordingEdit?.pieces.last?.start == 15)
        #expect(throws: Error.self) { try RecordingEdit.join([a, a], title: "", fill: false) }
    }

    @Test func repeatedEditsUseWallTimeAndUniqueBookmarks() throws {
        let a = sample("A", at: 0)
        let b = sample("B", at: 110)
        let c = sample("C", at: 125)
        let joined = try RecordingEdit.join([a, b], title: "AB", fill: false)
        let result = try RecordingEdit.join([joined, c], title: "ABC", fill: true)
        #expect(result.duration == 35)
        #expect(result.recordingEdit?.pieces.last?.gap == 5)
        let repeated = try RecordingEdit.join([joined, a], title: "ABA", fill: false)
        #expect(Set(repeated.bookmarks.map(\.id)).count == 3)
        let tail = try RecordingEdit.split(joined, at: 12, first: "A", second: "B")[1]
        #expect(tail.startedAt == b.startedAt.addingTimeInterval(2))
    }

    @Test func interruptedCaptionsRequestOnlyTheUncoveredTail() throws {
        var a = sample("A", at: 0)
        a.state = .interrupted
        a.duration = 40
        let b = sample("B", at: 60)
        let joined = try RecordingEdit.join([a, b], title: "AB", fill: false)
        let edit = try #require(joined.recordingEdit)
        let pending = edit.pieces.filter(\.needsText)
        #expect(pending.count == 1)
        #expect(pending.first?.offset == 9 && pending.first?.duration == 31)
        #expect(joined.utterances[2].start == 41)
    }

    @Test func replacementAndUndoRestoreMissingRanges() throws {
        let a = sample("A", at: 0)
        var b = sample("B", at: 20)
        b.utterances = []
        var joined = try RecordingEdit.join([a, b], title: "AB", fill: false)
        #expect(joined.recordingEdit?.pieces.map(\.needsText) == [false, true])
        joined.prepareForNewTranscript()
        #expect(joined.recordingEdit?.pieces.map(\.needsText) == [false, false])
        joined.restoreTranscript()
        #expect(joined.recordingEdit?.pieces.map(\.needsText) == [false, true])
        let cut = try RecordingEdit.split(a, at: 9, first: "A", second: "B")
        #expect(cut[1].recordingEdit?.pieces.first?.needsText == true)
    }

    @Test func nestedCutsKeepEveryWordAndRebaseReferences() throws {
        let a = sample("A", at: 0)
        let b = sample("B", at: 15)
        let joined = try RecordingEdit.join([a, b], title: "Joined", fill: false)
        let parts = try RecordingEdit.split(joined, at: 5, first: "First", second: "Second")
        #expect(parts[0].utterances.last?.end == 5)
        #expect(parts[0].utterances + parts[1].utterances != joined.utterances)
        #expect(parts.flatMap(\.utterances).map(\.text) == joined.utterances.map(\.text))
        #expect(parts[1].bookmarks.first?.time == 0)
        #expect(parts[1].recordingEdit?.pieces.first?.offset == 5)
        #expect(parts[1].recordingEdit?.pieces.last?.source == b.id)
        #expect(parts[1].recordingEdit?.pieces.last?.start == 5)
        #expect(parts[1].speakers.contains { $0.name == "B" })
        #expect(parts[0].recordingEdit?.group == parts[1].recordingEdit?.group)
        #expect(throws: Error.self) { try RecordingEdit.split(a, at: .nan, first: "", second: "") }
    }
}
