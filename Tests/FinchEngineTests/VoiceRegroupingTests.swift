import Foundation
import Testing
@testable import FinchEngine

struct VoiceRegroupingTests {
    let a = KnownVoice(name: "A", vector: [1,0])
    let b = KnownVoice(name: "B", vector: [0,1])

    private func fixture(_ labels: [String], count: Int) -> Meeting {
        var note = Meeting(title: "Project", origin: .room)
        let speakers = labels.map { note.addSpeaker(name: $0) }
        note.duration = Double(count * 10)
        note.tracks = [.microphone]
        for i in 0..<count {
            let start = Double(i * 10)
            note.utterances.append(Utterance(speaker: speakers[i % speakers.count], start: start,
                end: start + 5, text: "Line \(i)", track: .microphone, modelClip: i))
        }
        return note
    }

    @Test func splitsMixedNamedGroupAndRestoresExactTranscriptAndChecks() throws {
        var before = fixture(["A"], count: 5)
        let lines = before.utterances
        before.utterances[2].edited = true
        before.utterances[3].reviewedSpeaker = "p1"
        before.utterances[4].overlap = true
        before.voiceChecks = [VoiceCheck(line: lines[1], contact: b.id, primary: 0.7, verifier: 0.6)]
        before.recap.items = [RecapItem(kind: .action, body: "[[p1]] to review", owner: "p1", citation: lines[1].id)]
        before.previousRecap = before.recap
        before.splitSuggestion = SplitSuggestion(line: lines[1].id, first: "A", second: "B", reason: "", automatic: false)
        let ids = Dictionary(uniqueKeysWithValues: lines.map { ($0.id,b.id) })
        let outcome = VoiceRegrouping.apply(to: before, directory: [a,b], selected: [a.id,b.id], verified: ids,
                                            protected: [lines[0].id])
        let after = outcome.meeting
        #expect(outcome.changed == 1 && after.canUndoRegroup)
        #expect(after.speakers.count == 2 && after.speakers.last?.suggestedName == b.name)
        #expect(after.utterances.map(\.speaker) == ["p1","p2","p1","p1","p1"])
        var expected = before.utterances
        expected[1].speaker = "p2"
        #expect(after.utterances == expected)
        #expect(after.speakerChanges?.first.id == lines[1].id)
        #expect(after.recap.items[0].owner == "p2" && after.recap.items[0].body == before.recap.items[0].body)
        #expect(after.previousRecap == after.recap && after.voiceChecks == nil)
        #expect(!after.export(.json).contains(b.id.uuidString))
        var restored = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(after))
        restored.restoreTranscript()
        #expect(restored.utterances == before.utterances && restored.speakers == before.speakers)
        #expect(restored.recap == before.recap && restored.previousRecap == before.previousRecap)
        #expect(restored.voiceChecks == before.voiceChecks && restored.splitSuggestion == before.splitSuggestion)
        #expect(!restored.canUndoRegroup)
    }

    @Test func mergesVerifiedDuplicatesWithoutDraggingUncertainTurnsAlong() {
        var note = fixture(["","",""], count: 6)
        let lines = note.utterances
        note.recap.overview = "[[p2]]"
        let hits = [lines[0].id:a.id, lines[1].id:a.id, lines[2].id:a.id,
                    lines[3].id:a.id, lines[4].id:a.id, lines[5].id:UUID()]
        let result = VoiceRegrouping.apply(to: note, directory: [a,b], selected: [a.id,b.id], verified: hits, protected: [])
        #expect(result.changed == 3)
        #expect(result.meeting.utterances.map(\.speaker) == ["p1","p1","p1","p1","p1","p3"])
        #expect(result.meeting.speakers.map(\.id) == ["p1","p3"])
        #expect(result.meeting.recap.overview == "[[p1]]")
        #expect(result.meeting.speakers[1].suggestedName == nil)
        let repeated = VoiceRegrouping.apply(to: result.meeting, directory: [a,b], selected: [a.id,b.id], verified: hits, protected: [])
        #expect(repeated.changed == 0 && repeated.meeting == result.meeting)
        #expect(repeated.meeting.canUndoRegroup)
    }

    @Test func originalExamplesAndLearningSurviveAcrossEditedTimelines() throws {
        var note = fixture(["A"], count: 5)
        note.utterances[2].end = 28
        let lines = note.utterances
        var contact = a
        contact.attach(.init(source: note.id, line: lines[0].id, track: .microphone,
                             start: 0, seconds: 11, enhanced: false), at: 0)
        contact.corrections = [.init(source: note.id, lines: [lines[3].id], vector: [1,0])]
        note.utterances[1].reviewedSpeaker = "p1"
        let protected = VoiceRegrouping.protectedLines(note, directory: [contact])
        #expect(protected == Set(lines.prefix(4).map(\.id)))
        note.confirmedVoiceExamples = [lines[1].id]
        let prefix = fixture(["B"], count: 2)
        note.startedAt = prefix.startedAt.addingTimeInterval(40)
        let joined = try RecordingEdit.join([prefix,note], title: "Combined", fill: false)
        #expect(joined.utterances[3].reviewedSpeaker == joined.utterances[3].speaker)
        #expect(joined.confirmedVoiceExamples == [joined.utterances[3].id])
        let parts = try RecordingEdit.split(joined, at: 25, first: "Left", second: "Right")
        #expect(parts[0].confirmedVoiceExamples == nil && parts[1].confirmedVoiceExamples == joined.confirmedVoiceExamples)
        let locked = VoiceRegrouping.protectedLines(joined, directory: [contact])
        #expect(locked.contains(joined.utterances[2].id) && locked.contains(joined.utterances[3].id))
        #expect(!locked.contains(joined.utterances[4].id))
        var nested = b
        nested.attach(.init(source: joined.id, line: joined.utterances[4].id, track: .microphone,
                             start: joined.utterances[4].start, seconds: 4, enhanced: false), at: 0)
        var tail = fixture(["B"], count: 1)
        tail.startedAt = joined.recordingEnd
        let again = try RecordingEdit.join([joined,tail], title: "Combined again", fill: false)
        let inherited = VoiceRegrouping.protectedLines(again, directory: [nested],
                                                        timelines: [joined.id: try #require(joined.recordingEdit)])
        #expect(again.utterances[4].id != joined.utterances[4].id && inherited.contains(again.utterances[4].id))
    }

    @Test func noNamesakeIsChosenByOrderOrByExcludingAnotherContact() {
        var first = a
        first.department = "Engineering"
        var other = KnownVoice(name: "A", vector: [0.7,0.7])
        other.department = "Sales"
        for duplicate in [false, true] {
            let directory = duplicate ? [first,b] : [first,other,b]
            let note = fixture(duplicate ? ["A","A",""] : ["A","B",""], count: 6)
            let line = note.utterances[2]
            let result = VoiceRegrouping.apply(to: note, directory: directory, selected: [first.id,b.id],
                                               verified: [line.id:first.id], protected: [])
            let target = result.meeting.utterances[2].speaker
            #expect(target != "p1" && target != "p2" && target != "p3")
            #expect(result.meeting.speaker(target)?.suggestedName == (duplicate ? first.name : first.displayName))
            #expect(result.meeting.utterances[5] == note.utterances[5])
        }
    }

    @Test func swappingTwoTurnsWithTheSameGroupCountCanBeUndone() {
        var note = fixture(["A","B"], count: 4)
        let lines = note.utterances
        note.voiceContactIDs = [a.id]
        let hits = [lines[2].id:b.id, lines[3].id:a.id]
        let result = VoiceRegrouping.apply(to: note, directory: [a,b], selected: [a.id,b.id], verified: hits,
                                           protected: VoiceRegrouping.protectedLines(note, directory: [a,b]))
        #expect(result.meeting.utterances.map(\.speaker) == ["p1","p2","p2","p1"])
        #expect(result.meeting.speakerChanges?.changed == 2 && result.meeting.speakers == note.speakers)
        #expect(result.meeting.voiceContactIDs == [a.id])
        var restored = result.meeting
        restored.restoreTranscript()
        #expect(restored.utterances == note.utterances && restored.voiceContactIDs == [a.id])
    }
}
