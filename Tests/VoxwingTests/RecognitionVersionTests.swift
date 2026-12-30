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

    @Test func historyComparisonIgnoresOnlyNonTranscriptChanges() throws {
        var note = fixture()
        try note.beginVersion(.voices)
        let old = note.utterances[0]
        note.utterances[0] = .init(speaker: "p1", start: old.start, end: old.end, text: old.text,
                                   track: old.track, edited: true, modelClip: 3)
        let replacement = note.utterances[0]
        #expect(try note.pruneDuplicateTranscripts() == 1)
        #expect(note.utterances[0] == replacement)
        try note.beginVersion(.voices)
        note.utterances[0].end -= 0.1
        #expect(try note.pruneDuplicateTranscripts() == 0)
    }

    @Test func preservesEveryDistinctTranscriptAndCurrentSamples() throws {
        var note = fixture()
        let original = note.utterances
        try note.beginVersion(.transcript)
        note.utterances[0].text = "corrected"
        try note.beginVersion(.voices)
        note.utterances[2].speaker = note.addSpeaker(name: "Taylor")
        try note.beginVersion(.voices)
        note.meetingVoiceSamples = [note.utterances[2].id]
        note.utterances[0].voiceReference = .init(name: "A", contact: nil, offsets: 0..<4)
        let before = note.utterances
        #expect(try note.pruneDuplicateTranscripts() == 2)
        #expect(note.versions?.map(\.id) == [1])
        #expect(note.utterances == before && note.meetingVoiceSamples?.count == 1)
        #expect(try note.pruneDuplicateTranscripts() == 0)
        try note.selectVersion(1)
        #expect(note.utterances == original)
        try note.selectVersion(4)
        #expect(note.utterances == before)
    }

    @MainActor @Test func rebuildIgnoresLabelsAndRetainsOnlySavedAudio() throws {
        var m = fixture()
        m.speakers[0].isMixed = true
        let local = m.addSpeaker(name: "Legacy")
        m.utterances[0].speaker = local
        m.meetingVoiceSamples = [m.utterances[0].id]
        m.utterances[1].voiceIssue = .different
        m.utterances[1].shortAttribution = .unassigned
        m.confirmedVoiceExamples = [m.utterances[1].id]
        m.utterances[1].speaker = local
        #expect(m.sampleReferences(directory: [KnownVoice(name: "Legacy", vector: [1])], personal: nil).count == 1)
        let text = m.utterances.map(\.text)
        try m.beginVersion(.voices)
        m.prepareRecognition(directory: [], personal: nil)
        #expect(m.speakers.isEmpty && m.utterances.allSatisfy { $0.speaker.isEmpty && $0.voiceIssue == nil })
        let clips = SpeakerRecognition.windows(m)
        let alex = SpeakerRecognition.Identity("Alex", contact: UUID())
        let vector = MeetingVoiceIndex.Pair(first: [1,0], second: [1,0])
        let other = MeetingVoiceIndex.Pair(first: [0,1], second: [0,1])
        let bank = SpeakerRecognition.Bank(directory: [alex.id:[vector]], identities: [alex.id:alex])
        let rows = clips.enumerated().map { i, clip in
            SpeakerRecognition.Reading(clip: clip, vector: i == 0 ? vector : other, quality: 80, strong: false)
        }
        let (first, report) = try SpeakerRecognition.resolve(m, readings: rows, bank: bank, personal: nil, answers: [:], missing: 0)
        #expect(report.assigned == 1 && report.unresolved == 2 && report.prompts.first?.count == 2)
        #expect(report.prompts.first?.kind == .newVoice)
        #expect(first.mixedIDs.isEmpty && first.utterances.map(\.text) == text)
        #expect(SpeakerActivity(first).count(.voices) == 1 && SpeakerActivity(first).count(.pending) == 1)
        #expect(SpeakerActivity(first).members(.voices).map(\.name) == ["Alex"])
        #expect(SpeakerActivity(first).revealing(first.utterances[1].speaker, from: .voices) == .pending)
        #expect(first.utterances[0].voiceReference?.name == "Legacy")
        #expect(!first.export(.json).contains("Legacy"))
        var continuing = first
        continuing.prepareRecognition(directory: [], personal: nil)
        let (last, result) = try SpeakerRecognition.resolve(continuing, readings: rows, bank: bank, personal: nil,
            answers: [clips[1].id:.noise, clips[2].id:.person(.init("Guest", contact: nil))], missing: 0)
        #expect(last.versionNumber == 2 && last.versions?.count == 1)
        #expect(result.prompts.isEmpty && result.excluded == 1 && result.assigned == 2)
        #expect(last.utterances[0].voiceReference?.name == "Legacy")
        var pruned = last
        #expect(try pruned.pruneDuplicateTranscripts() == 1)
        #expect(pruned.versionNumber == 1 && pruned.utterances == last.utterances)
    }

    @Test func candidatesAreRankedAndUnusableTurnsAreAccountedFor() throws {
        var m = fixture()
        let a = SpeakerRecognition.Identity("A", contact: UUID())
        let b = SpeakerRecognition.Identity("B", contact: UUID())
        let v = MeetingVoiceIndex.Pair(first: [1,0,0], second: [1,0,0])
        let w = MeetingVoiceIndex.Pair(first: [0,1,0], second: [0,1,0])
        let bank = SpeakerRecognition.Bank(directory: [a.id:[v], b.id:[w]], identities: [a.id:a,b.id:b])
        for i in 0..<9 {
            m.utterances.append(.init(speaker: "p1", start: Double(20+i), end: Double(20+i)+0.4,
                                      text: "brief", track: .microphone))
        }
        m.prepareRecognition(directory: [], personal: nil)
        let clips = SpeakerRecognition.windows(m)
        let multi = SpeakerRecognition.Reading(clip: clips[0], vector: .init(first: [0.68,0.74,0], second: [0.68,0.74,0]), quality: 85, strong: false)
        let one = SpeakerRecognition.Reading(clip: clips[1], vector: .init(first: [0.46,0,0.89], second: [0.44,0,0.90]), quality: 75, strong: false)
        let (_, result) = try SpeakerRecognition.resolve(m, readings: [multi, one], bank: bank, personal: nil, answers: [:], missing: 0)
        #expect(result.prompts.first?.kind == .multiple)
        #expect(result.prompts.first?.candidates.map(\.id) == [b.id, a.id])
        #expect(result.prompts[1].kind == .one)
        #expect(result.voiceGroups.count == 2 && result.deferredGroups.count == 10)
        #expect(result.prompts.count == 12 && result.prompts.last?.kind == .insufficient)
        #expect(result.prompts.reduce(0) { $0 + $1.count } == result.unresolved)
    }

    @Test func shortlistRequiresBothModelsAndLimitsDistanceAndCount() {
        func candidate(_ name: String, _ a: Float, _ b: Float) -> SpeakerRecognition.Candidate {
            .init(person: .init(name, contact: nil), primary: a, verifier: b)
        }
        let first = candidate("A", 0.63, 0.67), second = candidate("B", 0.55, 0.53)
        let weak = candidate("C", 0.34, 0.40), far = candidate("D", 0.46, 0.42)
        let rows = [weak, second, first, far, candidate("E", 0.90, 0.39), candidate("F", 0.44, 0.90)]
        #expect(SpeakerRecognition.shortlist([rows]).map(\.id) == [first.id, second.id])
        #expect(SpeakerRecognition.shortlist([[weak]]).isEmpty)
        #expect(SpeakerRecognition.shortlist([[candidate("A", 0.45, 0.40)]]).count == 1)
        #expect(SpeakerRecognition.shortlist([rows + [candidate("G", 0.61, 0.61), candidate("H", 0.6, 0.6)]])
            .map(\.person.name) == ["A", "G", "H"])
        let low = candidate("A", 0.44, 0.39)
        #expect(SpeakerRecognition.shortlist([[first], [low], [low]]).isEmpty)
        #expect(SpeakerRecognition.shortlist([[first], [], []]).isEmpty)
        #expect(SpeakerRecognition.shortlist([[first], [], [first]]).first?.evidenceCount == 2)
        #expect(SpeakerRecognition.shortlist([[first], [first], [candidate("A", -1, -1)]]).isEmpty)
    }

    @Test func similarTurnsWithDifferentShortlistsVoteTogether() throws {
        var m = fixture()
        m.prepareRecognition(directory: [], personal: nil)
        let a = SpeakerRecognition.Identity("A", contact: UUID())
        let v = MeetingVoiceIndex.Pair(first: [1,0], second: [1,0])
        let bank = SpeakerRecognition.Bank(directory: [a.id:[v]], identities: [a.id:a])
        let clips = SpeakerRecognition.windows(m)
        func vector(_ score: Float) -> [Float] { [score, sqrt(1 - score * score)] }
        let rows = [Float(0.35), 0.52, 0.54].enumerated().map { i, score in
            SpeakerRecognition.Reading(clip: clips[i], vector: .init(first: vector(score), second: vector(score)),
                                       quality: 90-i, strong: false)
        }
        let (_, report) = try SpeakerRecognition.resolve(m, readings: rows, bank: bank, personal: nil, answers: [:], missing: 0)
        #expect(report.assigned == 0 && report.voiceGroups.count == 1)
        let group = try #require(report.voiceGroups.first)
        #expect(group.count == 3 && group.kind == .one)
        #expect(group.id == clips[1].id && group.canSample(a))
        var flagged = report
        flagged.separateNoise(Set(clips.map(\.id)))
        #expect(flagged.deferredGroups.count == 3 && flagged.voiceGroups.isEmpty)
        #expect(flagged.deferredGroups.allSatisfy { $0.count == 1 && $0.suggestedNoise && !$0.canSample(a) })
        let candidate = try #require(group.candidates.first)
        #expect(abs(candidate.primary - 0.47) < 0.001 && abs(candidate.verifier - 0.47) < 0.001)
        var changed = rows
        changed[0] = .init(clip: clips[0], vector: .init(first: vector(0.7), second: vector(0.7)), quality: 95, strong: false)
        let (_, next) = try SpeakerRecognition.resolve(m, readings: changed, bank: bank, personal: nil, answers: [:], missing: 0)
        #expect(next.assignedIDs == [clips[0].id] && next.voiceGroups.first?.count == 2)
        #expect(abs((next.voiceGroups.first?.candidates.first?.primary ?? 0) - 0.53) < 0.001)
    }

    @Test func alternativeCandidateNeedsSupportOnTheClipBeforeEnrollment() throws {
        var m = fixture()
        m.prepareRecognition(directory: [], personal: nil)
        let a = SpeakerRecognition.Identity("A", contact: UUID())
        let b = SpeakerRecognition.Identity("B", contact: UUID())
        let v = MeetingVoiceIndex.Pair(first: [1,0,0], second: [1,0,0])
        let w = MeetingVoiceIndex.Pair(first: [0,1,0], second: [0,1,0])
        let bank = SpeakerRecognition.Bank(directory: [a.id:[v], b.id:[w]], identities: [a.id:a,b.id:b])
        let clips = SpeakerRecognition.windows(m)
        let rows = [Float(0.41), 0.53, 0.52].enumerated().map { i, score in
            let vector: [Float] = [0.50, score, sqrt(0.75 - score * score)]
            return SpeakerRecognition.Reading(clip: clips[i], vector: .init(first: vector, second: vector),
                                              quality: 90-i, strong: false)
        }
        let (_, report) = try SpeakerRecognition.resolve(m, readings: rows, bank: bank, personal: nil, answers: [:], missing: 0)
        let group = try #require(report.voiceGroups.first)
        #expect(group.count == 3 && group.candidates.map(\.id) == [a.id, b.id])
        #expect(group.id == clips[0].id && group.canSample(a) && !group.canSample(b))
    }

    @Test func sharedAnchorCannotJoinDissimilarVoices() throws {
        let clips = SpeakerRecognition.windows(fixture())
        let inputs: [[Float]] = [[1,0], [0.7,0.714], [0.7,-0.714]]
        let rows = inputs.enumerated().map { i, v in
            SpeakerRecognition.Reading(clip: clips[i], vector: .init(first: v, second: v), quality: 90-i, strong: false)
        }
        #expect(try SpeakerRecognition.groups(rows).map(\.count) == [2,1])
    }

    @Test func briefAndOverlappingTurnsStaySeparateUntilExplicitlyReviewed() throws {
        var m = fixture()
        m.utterances[0].end = 1.1
        m.utterances[1].overlap = true
        m.prepareRecognition(directory: [], personal: nil)
        let rows = SpeakerRecognition.windows(m).map {
            SpeakerRecognition.Reading(clip: $0, vector: .init(first: [1,0], second: [1,0]), quality: 80, strong: false)
        }
        let (_, report) = try SpeakerRecognition.resolve(m, readings: rows, bank: .init(), personal: nil, answers: [:], missing: 0)
        #expect(report.deferredGroups.count == 2 && report.voiceGroups.count == 1)
        #expect(report.deferredGroups.allSatisfy { $0.count == 1 && $0.candidates.isEmpty })
        let answers = Dictionary(uniqueKeysWithValues: report.deferredGroups.map { ($0.id, SpeakerRecognition.Answer.noise) })
        let (updated, next) = try SpeakerRecognition.resolve(m, readings: rows, bank: .init(), personal: nil, answers: answers, missing: 0)
        #expect(next.excluded == 2 && next.unresolved == 1 && next.deferredGroups.isEmpty)
        #expect(updated.utterances.map(\.text) == m.utterances.map(\.text))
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
        let note = fixture()
        let clips = SpeakerRecognition.windows(note)
        #expect(clips.count == 3)
        let a = MeetingVoiceIndex.Pair(first: [1,0], second: [1,0])
        let b = MeetingVoiceIndex.Pair(first: [0,1], second: [0,1])
        let bank = SpeakerRecognition.Bank(directory: ["a":[a],"b":[b]])
        let q = SpeakerRecognition.Reading(clip: clips[0], vector: b, quality: 84, strong: false)
        #expect(bank.rank(q).winner == "b")
        let split = SpeakerRecognition.Reading(clip: clips[1], vector: .init(first: b.first, second: a.second), quality: 80, strong: false)
        #expect(bank.rank(split).winner == nil)
        let repeated = SpeakerRecognition.Reading(clip: clips[2], vector: b, quality: 70, strong: false)
        let groups = try SpeakerRecognition.groups([q,split,repeated])
        #expect(groups.map(\.count) == [2,1])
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

    @MainActor @Test func recognitionProgressBelongsToTheActiveJob() async throws {
        let app = Workspace(demo: false)
        let id = UUID()
        let step = SpeakerRecognition.Phase.comparing(current: 157, total: 725)
        app.run(id, "First") {
            let update = app.recognitionProgress(id)
            await update(step)
            #expect(app.recognitionPhase[id] == step)
            #expect(app.busy[id] == step.status)
            await update(.organizing)
            #expect(app.recognitionPhase[id] == .organizing)
        }
        let first = try #require(app.jobs[id])
        let stale = app.recognitionProgress(id)
        await first.value
        #expect(app.recognitionPhase[id] == nil)
        app.run(id, "Second") {
            await stale(step)
            #expect(app.recognitionPhase[id] == nil)
            let update = app.recognitionProgress(id)
            await update(step)
            app.cancel(id)
            await update(.organizing)
            #expect(app.recognitionPhase[id] == nil)
            #expect(app.busy[id] == String(localized: "Cancelling…"))
        }
        let second = try #require(app.jobs[id])
        await second.value
        #expect(app.busy[id] == nil)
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
