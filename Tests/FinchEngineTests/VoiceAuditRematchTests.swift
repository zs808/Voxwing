import Foundation
import Testing
@testable import FinchEngine

@Suite struct VoiceAuditRematchTests {
    typealias Index = MeetingVoiceIndex

    @Test func negativesVetoOnlyTheirOwnerAndNeverNominateTheRunnerUp() {
        let a = Index.Pair(first: [1,0], second: [1,0])
        let b = Index.Pair(first: [0,1], second: [0,1])
        let bank = ["a": [a], "b": [b]]
        let veto = Index.decision(a, bank: bank, duration: 3, shortTurn: false, current: "b", negatives: ["a": [a]])
        #expect(veto.winner == nil && veto.suspect)
        let other = Index.decision(a, bank: bank, duration: 3, shortTurn: false, current: "b", negatives: ["b": [a]])
        #expect(other.winner == "a")
        let noPositive = Index.decision(a, bank: [:], duration: 3, shortTurn: false, current: "b", negatives: ["b": [a]])
        #expect(noPositive.suspect && noPositive.winner == nil)
        let conflict = Index.Pair(first: [1,0], second: [0,1])
        #expect(Index.decision(conflict, bank: bank, duration: 3, shortTurn: false, current: "b").winner == nil)
    }

    @Test func fullMeetingHonorsEditsAndDoesNotLearnFromItsOwnMoves() async throws {
        var note = Meeting(title: "Demo", origin: .room)
        note.tracks = [.microphone, .system]
        let a = note.addSpeaker(name: "A"), b = note.addSpeaker(name: "B"), unnamed = note.addSpeaker()
        for (i,id) in [a, b, b, a, b, b, a, unnamed, b, b, b, b].enumerated() {
            let start = Double(i * 6)
            note.utterances.append(Utterance(speaker: id, start: start, end: start + 5, text: "Test \(i)",
                                              track: i == 7 ? .system : .microphone))
        }
        let lines = note.utterances
        note.confirmedVoiceExamples = [lines[0].id]
        note.meetingVoiceSamples = [lines[1].id]
        note.utterances[4].edited = true
        note.utterances[5].reviewedSpeaker = b
        note.utterances[8].overlap = true
        note.recap.items = [RecapItem(kind: .action, body: "Send", owner: b, citation: lines[2].id)]
        let clips = lines.map { VoiceAudit.Clip(line: $0, range: ($0.start + 1)..<($0.start + 4)) }
        var audit = VoiceAudit(checked: 10, eligible: 10, references: 2, conflicts: [
            .init(original: clips[1], sample: clips[9], alternate: clips[0]),
            .init(original: clips[1], sample: clips[10], alternate: clips[0])
        ], controls: [.init(original: clips[0], sample: clips[6], alternate: nil)])
        audit.solo[lines[2].id] = clips[2].range
        audit.rejected = [lines[11].id]
        let decisions: [UUID: VoiceAudit.Decision] = [lines[9].id: .flag(.different), lines[10].id: .assignAlternate,
                                                     lines[6].id: .keep]
        let saved = try #require(audit.applying(decisions, to: note, directory: [], timelines: [:]))
        let refs = audit.references(in: saved, choices: saved.meetingVoiceChoices)
        #expect(refs.count == 5)
        #expect(refs.filter(\.negative).map(\.range) == [clips[9].range])
        #expect(refs.contains { $0.speaker == a && $0.range == clips[10].range })
        #expect(refs.contains { $0.speaker == a && $0.range == clips[6].range })
        let result = try await audit.rematch(saved, choices: saved.meetingVoiceChoices, directory: [], timelines: [:],
            extract: { _, range in
                let n = Int(range.lowerBound / 6)
                if n == 2 { #expect(range == clips[2].range) }
                let vector: [Float] = n == 1 || n == 3 ? [0,1,0] : n == 9 ? [0,0,1] : [1,0,0]
                return Index.Pair(first: vector, second: vector)
            }, progress: { _ in })
        let updated = result.meeting
        let summary = try #require(updated.auditRematch)
        #expect(summary.checked == 3)
        #expect(summary.changed == Set([lines[2].id, lines[3].id, lines[7].id]))
        #expect(summary.uncertain == [lines[9].id])
        #expect(updated.utterances[2].speaker == a && updated.utterances[3].speaker == b)
        #expect(updated.utterances[7].speaker == a)
        #expect(updated.utterances[2].reviewedSpeaker == nil && !updated.utterances[2].edited)
        #expect(updated.recap.items[0].owner == a)
        #expect(audit.references(in: updated, choices: updated.meetingVoiceChoices).count == refs.count)
        for i in [0,1,4,5,6,8,9,10,11] { #expect(updated.utterances[i] == saved.utterances[i]) }
        var restored = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(updated))
        restored.restoreTranscript()
        #expect(restored.utterances == note.utterances && restored.speakers == note.speakers)
        #expect(restored.recap == note.recap && !restored.canUndoAudit && restored.auditRematch == nil)
        var later = updated
        later.reassign(lines[2].id, to: a)
        later.utterances[3].text = "Fix typo"
        later.utterances[3].edited = true
        later.restoreTranscript()
        #expect(later.utterances[2].speaker == a)
        #expect(later.utterances[3].speaker == a && later.utterances[3].text == "Fix typo")
    }
}
