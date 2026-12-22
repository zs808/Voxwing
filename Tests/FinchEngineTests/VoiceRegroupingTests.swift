import Foundation
import Testing
@testable import FinchEngine

struct VoiceRegroupingTests {
    @Test func correctingWordsDoesNotAuthorizeStitchingBriefAudioIntoASample() {
        var note = fixture(["A"], count: 2)
        note.utterances[0].text = "供应商"
        note.utterances[0].end = 1.2
        note.utterances[0].edited = true
        note.utterances[1].start = 1.2
        note.utterances[1].end = 3.2
        #expect(note.shortTurnIDs.isEmpty)
        #expect(note.unconfirmedBriefVoiceIDs == [note.utterances[0].id])
        #expect(EnrollmentClip.candidates(in: note).isEmpty)
        note.reassign(note.utterances[0].id, to: "p1")
        #expect(note.unconfirmedBriefVoiceIDs.isEmpty)
        #expect(EnrollmentClip.candidates(in: note)["p1"]?.count == 1)
    }

    @Test func shortVoiceNeedsAnIndependentMatchEvenInsideAUnanimousGroup() {
        var note = fixture([""], count: 3)
        note.utterances[2].end = 21.2
        note.utterances[2].text = "可以。"
        let ids = note.utterances.map(\.id)
        let strong = [ids[0]: a.id, ids[1]: a.id]
        let supported = TurnReview.withGroupSupport(note, directory: [a,b], strict: strong, candidates: [ids[2]: a.id])
        #expect(supported == strong)
        let result = VoiceRegrouping.apply(to: note, directory: [a,b], selected: [a.id,b.id],
            verified: [ids[0]: a.id, ids[1]: a.id, ids[2]: a.id], protected: [])
        var after = result.meeting
        #expect(after.utterances[2].speaker == "p1" && after.shortTurnIDs.isEmpty)
        #expect(after.speakerChanges?.changed == 1 && after.canUndoRegroup)
        after.restoreTranscript()
        #expect(after.shortTurnIDs == [ids[2]])
        #expect(after.utterances == note.utterances)
    }

    @Test func fastSpeechRetainsAttributionWithoutWeakeningTheVoiceThreshold() throws {
        var note = fixture([""], count: 3)
        note.utterances[2].end = 21.2
        note.utterances[2].text = "供应商"
        let ids = note.utterances.map(\.id)
        let strong = [ids[0]: a.id, ids[1]: a.id]
        #expect(note.shortTurnIDs.isEmpty)
        let probe = try #require(TurnReview.probes(note, track: .microphone).last)
        #expect(probe.needsStrongEvidence)
        #expect(TurnReview.withGroupSupport(note, directory: [a,b], strict: strong, candidates: [ids[2]: a.id]) == strong)
    }

    @Test func shortTurnsCannotBeConcatenatedForEnrollmentOrNameAnotherTurn() {
        var note = fixture(["",""], count: 1)
        note.invitees = ["Alex"]
        note.utterances[0].text = "Alex, is that fine?"
        for i in 0..<3 {
            let start = 5 + Double(i) * 1.1
            note.utterances.append(Utterance(speaker: "p2", start: start, end: start + 1.1,
                text: "OK", track: .microphone))
        }
        note.suggestParticipants()
        #expect(note.speakers[1].suggestedName == nil)
        #expect(EnrollmentClip.candidates(in: note)["p2"] == nil)
        #expect(!note.comparisonTracks.contains(.microphone))
        #expect(note.speakerExamples["p2"] == nil)
        note.utterances.append(Utterance(speaker: "p2", start: 11, end: 15, text: "Another sentence.", track: .microphone))
        #expect(VoiceProbe.candidates(in: note, for: ["p2"]).flatMap(\.ranges).allSatisfy { $0.lowerBound >= 11 })
    }

    let a = KnownVoice(name: "A", vector: [1,0])
    let b = KnownVoice(name: "B", vector: [0,1])

    @Test func meetingOnlyScoresRejectUnknownTiesAndModelDisagreement() {
        typealias Pair = MeetingVoiceIndex.Pair
        let x = Pair(first: [1,0], second: [1,0])
        let y = Pair(first: [0,1], second: [0,1])
        let one = ["p1": [x]]
        let both = ["p1": [x], "p2": [y]]
        #expect(MeetingVoiceIndex.match(x, bank: one) == "p1")
        #expect(MeetingVoiceIndex.match(y, bank: one) == nil)
        #expect(MeetingVoiceIndex.match(Pair(first: [0.5,0.86], second: [1,0]), bank: one) == nil)
        #expect(MeetingVoiceIndex.match(Pair(first: [1,0], second: [0,1]), bank: both) == nil)
        #expect(MeetingVoiceIndex.match(Pair(first: [1,1], second: [1,1]), bank: both) == nil)
        #expect(MeetingVoiceIndex.match(x, bank: ["p1":[x], "p2":[x]]) == nil)
        #expect(MeetingVoiceIndex.match(y, bank: both) == "p2")
        #expect(MeetingVoiceIndex.match(y, bank: both, duration: 0.79) == nil)
        #expect(MeetingVoiceIndex.match(y, bank: both, duration: 0.8) == "p2")
        let marginal = Pair(first: [0.57,0.82], second: [1,0])
        #expect(MeetingVoiceIndex.match(marginal, bank: one, duration: 1.49) == nil)
        #expect(MeetingVoiceIndex.match(marginal, bank: one, duration: 1.5) == "p1")
        #expect(MeetingVoiceIndex.match(marginal, bank: one, duration: 4, shortTurn: true) == nil)
        #expect(MeetingVoiceIndex.match(x, bank: one, duration: 4, shortTurn: true) == "p1")
    }

    @Test func drawnOutBackchannelsNeverTakeTheWeakGroupPath() throws {
        var note = fixture([""], count: 3)
        note.utterances[2].text = "是的，是的。"
        let probe = try #require(TurnReview.probes(note, track: .microphone).last)
        #expect(probe.length > 1.5 && probe.needsStrongEvidence)
        let verified = [note.utterances[0].id: a.id, note.utterances[1].id: a.id]
        let result = TurnReview.withGroupSupport(note, directory: [a,b], strict: verified,
                                                 candidates: [probe.line.id: a.id])
        #expect(result[probe.line.id] == nil)
    }

    @Test func meetingSamplesAreExplicitLocalAndRestoredWithTheirTranscript() throws {
        var note = fixture(["",""], count: 6)
        let chosen = note.utterances[2].id
        note.replaceMeetingSamples([chosen], replacing: [])
        #expect(note.meetingVoiceChoices["p1"]?.first?.id == chosen)
        #expect(VoiceRegrouping.protectedLines(note, directory: []).contains(chosen))
        #expect(note.comparisonTracks.isEmpty)
        note.applySpeakerMerges(["p1":"p2"])
        note.applySpeakerMerges(["p2":"p1"])
        #expect(note.speakers.count == 2 && note.previousTranscript == nil)
        #expect(!TurnReview.probes(note, track: .microphone).contains { $0.line.id == chosen })
        let saved = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(note))
        #expect(saved.meetingVoiceSamples == [chosen])
        #expect(!saved.export(.json).contains("meetingVoiceSamples"))
        note.prepareForNewTranscript()
        #expect(note.meetingVoiceSamples == nil)
        note.restoreTranscript()
        #expect(note.meetingVoiceSamples == [chosen])
        note.reassign(chosen, to: "p2")
        #expect(note.meetingVoiceSamples == nil)
        note.utterances[0].end = 1
        note.utterances[1].overlap = true
        note.utterances[4].end = note.utterances[5].start+1
        let usable = note.meetingVoiceChoices.values.flatMap { $0 }.map(\.id)
        #expect(!usable.contains(note.utterances[0].id) && !usable.contains(note.utterances[1].id))
        let last = note.meetingVoiceChoices["p2"]?.first { $0.id == note.utterances[5].id }
        #expect(last?.start == note.utterances[4].end)
        #expect(note.utterances[5].start == 50)
    }

    @Test func localRegroupClearsOnlyResidualHintsAndHonorsLaterSampleChanges() throws {
        var note = fixture(["A","","B"], count: 6)
        note.speakers[1].suggestVoice(a, similarity: 0.7)
        let first = note.utterances[0].id, moved = note.utterances[1].id, second = note.utterances[2].id
        note.meetingVoiceSamples = [first]
        note.voiceChecks = [VoiceCheck(line: note.utterances[4], contact: b.id, primary: 0.74, verifier: 0.68)]
        var prepared = note
        prepared.saveBeforeRegroup()
        let result = VoiceRegrouping.finish(note, prepared: prepared, targets: [moved:"p1"],
                                             protected: [first], meetingOnly: true)
        #expect(result.meeting.speakers[1].suggestedVoiceID == nil)
        #expect(result.meeting.speakers[1].suggestedName == nil)
        #expect(result.meeting.voiceChecks == note.voiceChecks)
        var revised = result.meeting
        revised.replaceMeetingSamples([second,moved], replacing: [first])
        revised.restoreTranscript()
        #expect(revised.meetingVoiceSamples == [second,moved])
        #expect(revised.utterances[1].speaker == "p1")
        #expect(revised.speakers == note.speakers)
        var cleared = result.meeting
        cleared.replaceMeetingSamples([], replacing: [first])
        cleared.restoreTranscript()
        #expect(cleared.meetingVoiceSamples == nil)
    }

    @Test func undoKeepsLaterCorrectionsWithoutReusingAnEmptiedSpeakerID() throws {
        var note = fixture(["A", "B"], count: 6)
        let rows = note.utterances
        note.recap.items = [RecapItem(kind: .action, body: "Task", owner: "p2", citation: rows[1].id)]
        note.previousRecap = note.recap
        var prepared = note
        prepared.saveBeforeRegroup()
        let result = VoiceRegrouping.finish(note, prepared: prepared,
            targets: [rows[1].id:"p1", rows[3].id:"p1", rows[5].id:"p1"], protected: [], meetingOnly: true)
        var revised = result.meeting
        let added = revised.addSpeaker(name: "C")
        #expect(added != "p2")
        revised.reassign(rows[1].id, to: added)
        revised.utterances[1].text = "Correction"
        revised.utterances[3].reviewedSpeaker = "p1"
        #expect(revised.speakerChanges != nil)
        revised.restoreTranscript()
        #expect(revised.utterances.map(\.speaker) == ["p1",added,"p1","p1","p1","p2"])
        #expect(revised.speaker(added)?.name == "C" && revised.speaker("p2")?.name == "B")
        #expect(revised.utterances[1].text == "Correction" && revised.utterances[1].edited)
        #expect(revised.utterances[3].reviewedSpeaker == "p1")
        #expect(revised.recap.items.first?.owner == added && revised.previousRecap == revised.recap)
    }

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

    @Test func regroupClearsStaleNamesOnUnverifiedLeftovers() {
        var note = fixture(["", ""], count: 4)
        note.speakers[0].suggestVoice(a, similarity: 0.8)
        note.speakers[1].suggestVoice(a, similarity: 0.7)
        let ids = note.utterances.map(\.id)
        let hits = [ids[0]:a.id, ids[1]:a.id, ids[2]:a.id]
        let result = VoiceRegrouping.apply(to: note, directory: [a,b], selected: [a.id,b.id], verified: hits, protected: [])
        #expect(result.changed == 1)
        #expect(result.meeting.utterances.map(\.speaker) == ["p1","p1","p1","p2"])
        #expect(result.meeting.speakers[0].suggestedVoiceID == a.id)
        #expect(result.meeting.speakers[1].suggestedVoiceID == nil)
        #expect(result.meeting.speakers[1].suggestedName == nil)
        #expect(result.meeting.voiceConsolidation(in: [a,b]).isEmpty)
        var undone = result.meeting
        undone.restoreTranscript()
        #expect(undone.speakers == note.speakers)
    }

    @Test func untouchedVoiceHintsSurviveARegroupElsewhere() {
        var note = fixture(["", "", ""], count: 6)
        note.speakers[2].suggestVoice(a, similarity: 0.75)
        let hits = Dictionary(uniqueKeysWithValues: note.utterances.filter { $0.speaker != "p3" }.map { ($0.id, a.id) })
        let result = VoiceRegrouping.apply(to: note, directory: [a,b], selected: [a.id,b.id], verified: hits, protected: [])
        #expect(result.meeting.speaker("p3") == note.speaker("p3"))
        #expect(result.unnamed == 0)
        #expect(result.matched == 4 && result.changed == 2)
    }

    @Test func shortTurnsRequireBothModelsAndUnanimousIndependentEvidence() {
        var note = fixture([""], count: 5)
        let lines = note.utterances
        let p = TurnReview.Hit(id: a.id, score: 0.40, gap: 0.09)
        let q = TurnReview.Hit(id: a.id, score: 0.35, gap: 0.07)
        #expect(TurnReview.corroborated(p, q, length: 0.8))
        #expect(!TurnReview.corroborated(p, q, length: 0.79))
        #expect(!TurnReview.corroborated(p, .init(id: b.id, score: 0.8, gap: 0.4), length: 1.0))
        #expect(!TurnReview.corroborated(p, .init(id: a.id, score: 0.8, gap: 0.03), length: 1.0))
        let weak = [lines[2].id:a.id, lines[3].id:b.id, lines[4].id:a.id]
        let solo = [lines[0].id:a.id]
        let strict = [lines[0].id:a.id, lines[1].id:a.id]
        let mixed = [lines[0].id:a.id, lines[1].id:a.id, lines[3].id:b.id]
        func support(_ source: Meeting, _ confirmed: [UUID:UUID]) -> [UUID:UUID] {
            TurnReview.withGroupSupport(source, directory: [a,b], strict: confirmed, candidates: weak)
        }
        #expect(support(note, solo) == solo)
        #expect(support(note, mixed) == mixed)
        let hits = support(note, strict)
        #expect(hits.count == 4 && hits[lines[3].id] == nil)
        let result = VoiceRegrouping.apply(to: note, directory: [a,b], selected: [a.id,b.id],
                                            verified: hits, protected: [lines[4].id])
        #expect(result.matched == 3 && result.unnamed == 2)
        #expect(result.meeting.utterances[4] == lines[4])
        note.voiceChecks = [VoiceCheck(line: lines[0], contact: b.id, primary: 0.7, verifier: 0.6)]
        #expect(support(note, strict) == strict)
        note.voiceChecks = nil
        note.speakers[0].suggestVoice(b, similarity: 0.7)
        #expect(support(note, strict) == strict)
        note.speakers[0].name = "Manual"
        #expect(support(note, strict) == strict)
    }

    @Test func voiceGroupsRequireContactIdentityAndRespectRosterAndManualReview() throws {
        var note = fixture(["","","","","","","",""], count: 8)
        let other = KnownVoice(name: a.name, vector: [0.3,0.7])
        for i in note.speakers.indices { note.speakers[i].suggestVoice(i == 2 ? other : a, similarity: nil) }
        note.utterances[3].reviewedSpeaker = "p4"
        note.utterances[4].overlap = true
        note.speakers[5].isNoise = true
        note.confirmedVoiceExamples = [note.utterances[6].id]
        note.voiceChecks = [VoiceCheck(line: note.utterances[7], contact: b.id, primary: 0.7, verifier: 0.8)]
        let people = [a,b,other]
        #expect(note.voiceConsolidation(in: people) == ["p2":"p1"])
        note.voiceContactIDs = [b.id]
        #expect(note.voiceConsolidation(in: people).isEmpty)
        note.voiceContactIDs = nil
        let data = try JSONEncoder().encode(note)
        let decoded = try JSONDecoder().decode(Meeting.self, from: data)
        #expect(decoded.speakers[1].suggestedVoiceID == a.id)
        #expect(!note.export(.json).contains(a.id.uuidString))
        note.resetVoiceMatches()
        #expect(note.speakers.allSatisfy { $0.suggestedVoiceID == nil })
        #expect(!note.hasRepeatedVoiceHints)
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
        #expect(protected == [lines[0].id, lines[1].id, lines[3].id])
        #expect(!protected.contains(lines[2].id)) // Longest in a named group, never confirmed.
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
        var edited = again
        edited.utterances = [again.utterances.first!, again.utterances[4]]
        edited.confirmedVoiceExamples = nil
        var alias = edited.addSpeaker()
        edited.utterances[0].speaker = alias
        edited.speakers[edited.speakers.count - 1].suggestVoice(a, similarity: nil)
        alias = edited.addSpeaker()
        edited.utterances[1].speaker = alias
        edited.speakers[edited.speakers.count - 1].suggestVoice(a, similarity: nil)
        edited.speakers = Array(edited.speakers.suffix(2))
        #expect(edited.voiceConsolidation(in: [a,nested]).count == 1)
        let timelines = [joined.id: try #require(joined.recordingEdit)]
        #expect(edited.voiceConsolidation(in: [a,nested], timelines: timelines).isEmpty)
        var original = note
        original.speakers = []
        original.utterances = [lines[0], lines[2]]
        for i in 0..<2 {
            let id = original.addSpeaker()
            original.utterances[i].speaker = id
            original.speakers[i].suggestVoice(a, similarity: nil)
        }
        #expect(original.voiceConsolidation(in: [a,nested]).count == 1)
        #expect(original.voiceConsolidation(in: [a,nested], timelines: timelines).isEmpty)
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
