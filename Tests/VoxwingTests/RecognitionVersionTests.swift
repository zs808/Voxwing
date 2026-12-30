import Foundation
import Testing
import CryptoKit
@testable import FinchEngine
@testable import Voxwing

struct RecognitionVersionTests {
    private func fixture() -> Meeting {
        var m = Meeting(title: "V1", origin: .room)
        m.tracks = [.microphone]
        let id = m.addSpeaker(name: "Alex")
        m.utterances = (0..<3).map { i in
            Utterance(speaker: id, start: Double(i*6), end: Double(i*6+5), text: "original", track: .microphone)
        }
        m.reassign(m.utterances[0].id, to: id)
        return m
    }

    @Test func splitAnonymousClusterNeverKeepsUnverifiedMembers() {
        var m = fixture()
        let old = m.addSpeaker()
        let ids = Set(m.utterances.map(\.id))
        let members = [old: ids]
        let same = m.anonymousDestination(for: ids, members: members)
        let split = m.anonymousDestination(for: Set(ids.prefix(2)), members: members)
        #expect(same == old)
        #expect(split != old)
    }

    @Test func nonLinearSwitchPersistsAndDoesNotExportHistory() throws {
        var m = fixture()
        let original = m.utterances
        m.replaceRecap(Recap(overview: "second"), renamingTo: "V2")
        try m.beginVersion(.voices)
        m.utterances[0].speaker = m.addSpeaker(name: "New")
        m.title = "V3"
        m.notes = "Keep notes"
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NotebookVault(directory: root, key: SymmetricKey(size: .bits256))
        try vault.save(m)
        var n = try #require(try vault.load().meetings.first)
        try n.selectVersion(1)
        #expect(n.title == "V1" && n.utterances == original && n.recap.isEmpty)
        #expect(n.notes == m.notes)
        try n.beginVersion(.manual)
        #expect(n.versionNumber == 4)
        n.title = "V4"
        try n.selectVersion(3)
        #expect(n.title == m.title && n.utterances == m.utterances)
        try n.selectVersion(2)
        #expect(n.title == "V2" && n.recap.overview == "second" && n.speakers.count == 1)
        #expect(!n.export(.json).contains("\"versions\""))
        try n.selectVersion(4)
        #expect(n.title == "V4" && n.versions?.count == 3)
    }

    @Test func firstVersionKeepsCurrentContentOnly() throws {
        var m = fixture()
        m.previousRecap = Recap(overview: "old")
        m.saveTranscriptRevision()
        m.discardLegacyUndo()
        #expect(m.versionNumber == 1 && m.previousRecap == nil && m.previousTranscript == nil)
        #expect(m.utterances.count == 3 && m.title == "V1")
        m.prepareForNewTranscript()
        #expect(m.versionNumber == 2)
    }

    @Test func reviewedNamesDoNotVoteOrForceAnAssignment() throws {
        var note = fixture()
        let clips = SpeakerRecognition.windows(note)
        #expect(clips.count == 3)
        let a = MeetingVoiceIndex.Pair(first: [1,0], second: [1,0])
        let b = MeetingVoiceIndex.Pair(first: [0,1], second: [0,1])
        let bank = SpeakerRecognition.Bank(directory: ["a":[a],"b":[b]])
        let q = SpeakerRecognition.Reading(clip: clips[0], vector: b, quality: 84, strong: false)
        #expect(bank.rank(q).winner == "b")
        let split = SpeakerRecognition.Reading(clip: clips[1], vector: .init(first: b.first, second: a.second), quality: 80, strong: false)
        #expect(bank.rank(split).winner == nil && bank.rank(split).conflict)
        let repeated = SpeakerRecognition.Reading(clip: clips[2], vector: b, quality: 70, strong: false)
        let groups = try SpeakerRecognition.groups([q,split,repeated])
        #expect(groups.map(\.count) == [2,1])
        let id = note.addSpeaker(name: "Blair")
        note.applyRecognition([clips[0].id:id], samples: [clips[2].id])
        #expect(note.utterances[0].speaker == id && note.utterances[0].reviewedSpeaker == nil)
        #expect(note.mixedIDs.contains(note.utterances[1].speaker))
        #expect(note.utterances[2].speaker == clips[2].speaker)
    }

    @Test func localEvidenceCannotVoteForItself() {
        let clip = SpeakerRecognition.windows(fixture())[0]
        let vector = MeetingVoiceIndex.Pair(first: [1,0], second: [1,0])
        let query = SpeakerRecognition.Reading(clip: clip, vector: vector, quality: 84, strong: false)
        var bank = SpeakerRecognition.Bank(local: ["a":[(clip.id,vector)]])
        #expect(bank.rank(query).winner == nil)
        bank.local["a"]?.append((UUID(),vector))
        #expect(bank.rank(query).winner == "a")
    }

    @MainActor @Test func staleAnswersCannotStartAJob() {
        let app = Workspace(demo: false)
        var source = fixture()
        app.meetings = [source]
        source.title = "changed"
        #expect(throws: (any Error).self) { try app.submitAnswers(source, answers: []) }
        #expect(app.jobs[source.id] == nil)
    }
}
