import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchAudio
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct VoiceDirectoryTests {
    @Test func turnBackendDefaultsToNeuralEngineAndPersistsPerChoice() throws {
        var prefs = Preferences()
        let old = try JSONEncoder().encode(prefs)
        #expect(!String(decoding: old, as: UTF8.self).contains("reviewBackend"))
        #expect(try JSONDecoder().decode(Preferences.self, from: old).voiceBackend == .neuralEngine)
        for choice in TurnBackend.allCases {
            prefs.voiceBackend = choice
            let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
            #expect(decoded.voiceBackend == choice)
        }
    }

    @Test func enrollmentDraftFollowsClipIDsThroughRankingAndContactChanges() throws {
        var note = Meeting(title: "Review", origin: .room)
        note.tracks = [.microphone]
        let people = ["A", "B", "C"].map { KnownVoice(name: $0, vector: [1, 0]) }
        let speakers = people.map { note.addSpeaker(name: $0.name) }
        for i in 0..<30 {
            let start = Double(i * 8)
            note.utterances.append(Utterance(speaker: speakers[i % 3], start: start, end: start + 5,
                                              text: "Speech", track: .microphone))
        }
        let rows = EnrollmentRow.rows(note, contacts: people, select: false)
        var draft = EnrollmentDraft(rows)
        let targets = draft.targets
        #expect(draft.confirmed(rows).isEmpty)
        for row in rows {
            for clip in row.clips.prefix(5) {
                draft[row.id][includes: clip.id] = true
                draft[row.id][includes: clip.id] = true
            }
            #expect(draft[row.id].count == 5)
        }
        #expect(draft.count == 3)
        #expect(draft.targets == targets)
        let initial = rows[0].clips.prefix(5).map(\.id)
        let scores = Dictionary(uniqueKeysWithValues: initial.enumerated().map {
            ($0.element, VoiceQuality.Rank(score: 90 + $0.offset, issue: false, duplicate: false))
        })
        draft.finishRanking(scores, for: targets)
        #expect(draft.confirmed(rows)[0].chosen.map(\.id) == Array(initial.reversed()))
        draft[speakers[0]][includes: initial[0]] = false
        #expect(draft.ratings == scores)
        draft.targets[speakers[0]] = nil
        #expect(draft.ratings == nil)
        draft.finishRanking(scores, for: targets)
        #expect(draft.ratings == nil)
        draft.finishRanking([:], for: draft.targets)
        #expect(draft.ratings?.isEmpty == true)
        for clip in rows[1].clips { draft[speakers[1]][includes: clip.id] = false }
        let confirmed = draft.confirmed(rows)
        try #require(confirmed.count == 2 && draft.count == 2)
        #expect(confirmed[0].chosen.map(\.id) == Array(initial.dropFirst()))
        #expect(confirmed[0].contact == nil)
        #expect(confirmed[1].contact == people[2].id && confirmed[1].chosen.count == 5)
        #expect(rows.allSatisfy { $0.selected.isEmpty })
    }

    @Test func removingLocalMatchesLeavesHistoryNamesAndDirectoryAlone() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let contact = KnownVoice(name: "A", vector: [1,0])
        app.knownVoices = [contact]
        try vault.saveVoices([contact])
        var note = Meeting(title: "Saved", origin: .imported)
        let p = note.addSpeaker(name: "B")
        _ = note.addSpeaker()
        _ = note.addSpeaker()
        note.speakers[1].suggestVoice(contact, similarity: 0.73)
        note.speakers[2].suggestedName = "Calendar"
        note.utterances = [Utterance(speaker: p, start: 0, end: 5, text: "same", track: .imported)]
        note.voiceChecks = [VoiceCheck(line: note.utterances[0], contact: contact.id, primary: 0.7, verifier: 0.6)]
        #expect(!note.export(.json).contains(contact.id.uuidString))
        let before = note
        note.resetVoiceMatches()
        #expect(note.voiceChecks == nil && note.speakers[1].suggestedName == nil)
        #expect(note.speakers[0].name == "B" && note.speakers[2].suggestedName == "Calendar")
        #expect(before.utterances == note.utterances && note.title == "Saved")
        #expect(try vault.loadVoices() == [contact])
    }

    @Test func acceptingOneTurnNeverRenamesTheWholeGroupOrLearnsIt() throws {
        let person = KnownVoice(name: "B", vector: [1,2])
        var note = Meeting(title: "History", origin: .room)
        let a = note.addSpeaker(name: "A")
        let b = note.addSpeaker(name: "B")
        note.utterances = [
            Utterance(speaker: a, start: 0, end: 5, text: "one", track: .microphone),
            Utterance(speaker: a, start: 6, end: 11, text: "two", track: .microphone)
        ]
        let checks = note.utterances.map { VoiceCheck(line: $0, contact: person.id, primary: 0.7, verifier: 0.6) }
        note.voiceChecks = checks
        var ambiguous = note
        ambiguous.decide(checks[0], use: person, ambiguous: true)
        #expect(ambiguous.utterances[0].speaker != b && ambiguous.speakers.count == 3)
        #expect(ambiguous.speakers.last?.confirmedVoiceID == person.id)
        note.decide(checks[0], use: person)
        #expect(note.voiceChecks == [checks[1]])
        #expect(note.utterances.map(\.speaker) == [b,a] && note.utterances.map(\.text) == ["one","two"])
        note.decide(checks[1], use: nil)
        #expect(note.voiceChecks == nil && note.utterances[1].reviewedSpeaker == a)
        #expect(!note.utterances[1].edited && note.utterances[0].edited)
        #expect(TurnReview.probes(note, track: .microphone).isEmpty)
        note.decide(checks[1], use: person)
        #expect(note.utterances[1].speaker == a)
    }

    @Test func batchSkipsOtherOwnersAndPreservesAudioLinkOnCleanup() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Demo", origin: .room)
        note.tracks = [.microphone]
        let p = note.addSpeaker(name: "A")
        note.utterances = [Utterance(speaker: p, start: 0, end: 5, text: "solo", track: .microphone)]
        app.meetings = [note]
        var a = KnownVoice(name: "A", vector: [1,0])
        let old = KnownVoice.Evidence(source: note.id, line: note.utterances[0].id, track: .microphone,
                                      start: 0, seconds: 5, enhanced: false)
        a.attach(old, at: 0)
        let b = KnownVoice(name: "B", vector: [0,1])
        app.knownVoices = [a,b]
        #expect(EnrollmentRow.rows(note, contacts: [a,b], select: false).first?.selected.isEmpty == true)
        let batch = EnrollmentBatch(entries: [.init(name: "B", contact: b.id, vectors: [[1,0],[0.9,0.1],[0.1,0.9]],
            reference: Data([1]), records: [nil,old,nil], referenceIndex: 1)])
        var changed = note
        changed.rename(p, to: "Different speaker")
        app.meetings = [changed]
        #expect(throws: Workspace.WorkflowError.self) { try app.storeEnrollment(batch, source: note) }
        #expect(app.knownVoices == [a,b])
        app.meetings = [note]
        #expect(try app.storeEnrollment(batch, source: note) == 1)
        let saved = try #require(try vault.loadVoices().last)
        #expect(saved.samples.count == 2 && saved.referenceMP3 == nil && app.knownVoices.first == a)
        try app.saveCleanedVoice(saved, originals: [1], learned: [])
        #expect(try vault.loadVoices() == [a,b])
        #expect(throws: Workspace.WorkflowError.self) { try app.saveCleanedVoice(saved, originals: [0], learned: []) }
        #expect(try vault.loadVoices() == [a,b])
    }

    private func scratch() throws -> Workspace {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        app.vault = try NotebookVault(directory: home, key: SymmetricKey(size: .bits256))
        app.sessionGate = SessionGate(consoleReady: { true })
        return app
    }

    @Test func personalContactPersistsSwitchesAndClearsWithoutRewritingMeetingsOrSamples() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let a = KnownVoice(name: "Alex", vector: [1])
        let b = KnownVoice(name: "Bob", vector: [2])
        try vault.saveVoices([a, b])
        app.knownVoices = try vault.loadVoices()
        var note = Meeting(title: "Review", origin: .room)
        let id = note.addSpeaker(name: a.name)
        note.recap.items = [RecapItem(kind: .action, body: "Plan", owner: id)]
        app.meetings = [note]
        try Preferences().save(to: vault)
        #expect(try Preferences.read(from: vault).personalVoiceID == nil)
        try app.setPersonalVoice(a.id)
        #expect(try Preferences.read(from: vault).personalVoiceID == a.id)
        #expect(note.speakers[0].belongsToMe(app.personalVoice))
        #expect(throws: (any Error).self) { try app.setPersonalVoice(UUID()) }
        #expect(app.personalVoice?.id == a.id)
        try app.setPersonalVoice(b.id)
        #expect(!note.speakers[0].belongsToMe(app.personalVoice))
        #expect(try Preferences.read(from: vault).personalVoiceID == b.id)
        try app.setPersonalVoice(nil)
        #expect(app.personalVoice == nil)
        #expect(try Preferences.read(from: vault).personalVoiceID == nil)
        #expect(try vault.loadVoices() == [a, b])
        try app.setPersonalVoice(a.id)
        try app.editVoice(a, name: "Ali", department: "QA")
        #expect(app.personalVoice?.displayName == "Ali · QA")
        app.destroy(.voice(a.id))
        #expect(app.personalVoice == nil)
        #expect(try Preferences.read(from: vault).personalVoiceID == nil)
        #expect(app.meetings == [note])
    }

    @Test func selectingAContactDistinguishesNamesWithoutExposingTheLocalID() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let a = KnownVoice(name: "Alex", vector: [1])
        let b = KnownVoice(name: "Alex", vector: [2])
        app.knownVoices = [a, b]
        try app.setPersonalVoice(a.id)
        var note = Meeting(title: "Call", origin: .call)
        let id = note.addSpeaker()
        note.speakers[0].suggestVoice(a, similarity: 0.92)
        app.meetings = [note]
        try app.confirmSpeaker(note.speakers[0], in: note, name: a.name, selected: a.id)
        var saved = try #require(app.meeting(note.id))
        #expect(saved.speakers[0].suggestedVoiceID == nil)
        #expect(saved.speakers[0].confirmedVoiceID == a.id)
        #expect(saved.speakers[0].belongsToMe(app.personalVoice))
        #expect(!saved.export(.json).contains(a.id.uuidString))
        try app.setPersonalVoice(b.id)
        #expect(!saved.speakers[0].belongsToMe(app.personalVoice))
        saved.rename(id, to: "Other")
        #expect(saved.speakers[0].confirmedVoiceID == nil)
    }

    @Test func confirmingNewOrDepartmentQualifiedNamesakesPreservesTheirIdentity() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.knownVoices = [KnownVoice(name: "Alex", vector: [1,0])]
        let id = try #require(try app.enroll(name: "Alex", vector: [0,1], department: "QA"))
        let person = try #require(app.knownVoices.first { $0.id == id })
        try app.setPersonalVoice(id)
        var note = Meeting(title: "Past", origin: .room)
        note.addSpeaker()
        note.addSpeaker()
        note.speakers[1].suggestVoice(person, similarity: nil)
        note.speakers[1].suggestedName = person.displayName
        app.meetings = [note]
        try app.confirmSpeaker(note.speakers[0], in: note, name: person.name, selected: id)
        try app.confirmSpeaker(note.speakers[1], in: note, name: person.displayName, selected: id)
        try app.editVoice(person, name: "Taylor", department: "Design")
        let saved = try #require(app.meeting(note.id))
        #expect(saved.speakers.map(\.confirmedVoiceID) == [id, id])
        #expect(saved.speakers.allSatisfy { $0.belongsToMe(app.personalVoice) })
    }

    @Test func reusingAnOldNameDoesNotMergeTwoConfirmedPeople() throws {
        let old = KnownVoice(name: "Taylor", vector: [1,0])
        let new = KnownVoice(name: "Alex", vector: [0,1])
        var note = Meeting(title: "History", origin: .room)
        let a = note.addSpeaker()
        note.rename(a, to: "Alex", voiceID: old.id)
        let b = note.addSpeaker()
        note.speakers[1].suggestVoice(new, similarity: nil)
        note.utterances = [Utterance(speaker: b, start: 0, end: 5, text: "Plan", track: .microphone)]
        let directory = [old, new]
        #expect(SpeakerMergeSelection.match("Alex", for: note.speakers[1], in: note, directory: directory) == nil)
        #expect(note.voiceConsolidation(in: directory).isEmpty)
        let index = VoiceIdentityIndex(directory)
        #expect(index.confirmedSpeakers(note.speakers)[old.id]?.first?.id == a)
        #expect(index.confirmedSpeakers(note.speakers)[new.id] == nil)
        var joined = Meeting(title: "Joined", origin: .call)
        let mic = joined.addSpeaker(isMe: true)
        joined.rename(mic, to: "Alex", voiceID: new.id)
        note.speakers[0].isMe = true
        joined.appendTranscript(note, at: 1)
        #expect(joined.speakers.filter(\.isMe).compactMap(\.confirmedVoiceID) == [new.id, old.id])
    }

    @Test func adoptingAnOldSuggestionUsesTheCurrentNameOfTheSamePerson() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var original = KnownVoice(name: "Lee", vector: [1,0])
        var note = Meeting(title: "History", origin: .room)
        note.addSpeaker()
        note.speakers[0].suggestVoice(original, similarity: nil)
        app.meetings = [note]
        let speaker = note.speakers[0]
        original.name = "Alice"
        let other = KnownVoice(name: "Lee", vector: [0,1])
        app.knownVoices = [original, other]
        #expect(VoiceLearning.suggestion(for: speaker, in: [other]) == nil)
        #expect(throws: (any Error).self) {
            try app.confirmSpeaker(speaker, in: note, name: "Lee", selected: original.id)
        }
        #expect(app.meeting(note.id) == note)
        let current = try #require(VoiceLearning.suggestion(for: speaker, in: app.knownVoices))
        #expect(current == "Alice")
        try app.confirmSpeaker(speaker, in: note, name: current, selected: original.id)
        #expect(app.meeting(note.id)?.speakers.first?.confirmedVoiceID == original.id)
    }

    @Test func embeddingsAloneAreNotPlayable() throws {
        let player = VoiceReferencePlayer()
        let contact = KnownVoice(name: "Test", vector: [1])
        try player.toggle(contact)
        #expect(player.contactID == nil)
    }

    @Test func enrollingAgainCanAttachAudioButKeepsThePreviousReferenceByDefault() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Meeting", origin: .room)
        note.tracks = [.microphone]
        let person = note.addSpeaker(name: "A")
        let line = Utterance(speaker: person, start: 0, end: 5, text: "sample", track: .microphone)
        note.utterances = [line]
        app.meetings = [note]
        var contact = KnownVoice(name: "A", vector: [1,0])
        let item = KnownVoice.Evidence(source: note.id, line: line.id, track: .microphone, start: 0, seconds: 5, enhanced: false)
        contact.attach(item, at: 0)
        app.knownVoices = [contact]
        let first = EnrollmentBatch(entries: [.init(name: "A", contact: contact.id, vectors: [contact.vector],
            reference: Data([1]), records: [item], referenceIndex: 0)])
        let trimmed = KnownVoice.Evidence(source: note.id, line: line.id, track: .microphone,
                                           start: 0.15, seconds: 4.7, enhanced: false)
        let different = EnrollmentBatch(entries: [.init(name: "A", contact: contact.id, vectors: [[0.99,0.01]],
            reference: Data([3]), records: [trimmed], referenceIndex: 0)])
        #expect(try app.storeEnrollment(different, source: note) == 0)
        #expect(app.knownVoices == [contact])
        #expect(try app.storeEnrollment(first, source: note) == 1)
        let second = EnrollmentBatch(entries: [.init(name: "A", contact: contact.id, vectors: [[0.9,0.1]],
            reference: Data([2]), records: [], referenceIndex: 0)])
        #expect(try app.storeEnrollment(second, source: note) == 1)
        let saved = try #require(try vault.loadVoices().first)
        #expect(saved.referenceMP3 == Data([1]) && saved.referenceSample == 0 && saved.samples.count == 2)
        note.localOnly = true
        #expect(!app.allowsReference(from: note))
        note.localOnly = false
        note.state = .recording
        #expect(!app.allowsReference(from: note))
    }

    @concurrent private static func synthesize(_ text: String, to audio: URL, voice: String = "Samantha") async throws {
        let say = Process()
        say.executableURL = URL(filePath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", audio.path, "--file-format=caff", "--data-format=LEI16@16000", text]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)
    }

    @Test func regroupRosterAndPreviewConfirmationAreLocal() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "History", origin: .room)
        let p = note.addSpeaker()
        note.tracks = [.microphone]
        note.utterances = [Utterance(speaker: p, start: 0, end: 4, text: "Short", track: .microphone),
                           Utterance(speaker: p, start: 5, end: 14, text: "Preview", track: .microphone)]
        var a = KnownVoice(name: "A", vector: [1])
        var b = KnownVoice(name: "B", vector: [2])
        let c = KnownVoice(name: "C", vector: [3])
        a.referenceMP3 = Data([1])
        b.referenceMP3 = Data([2])
        note.voiceContactIDs = [a.id, c.id]
        var roster = RegroupParticipants(note: note, directory: [a,b,c])
        #expect(roster.selected == [a.id] && !roster.valid)
        roster.selected.insert(b.id)
        #expect(roster.valid && note.voiceContactIDs == [a.id,c.id])
        try #require(app.insert(note))
        try app.confirmSpeaker(note.speakers[0], in: note, name: "A", learn: nil)
        let saved = try #require(app.meeting(note.id))
        #expect(saved.confirmedVoiceExamples == [note.utterances[1].id] && saved.utterances == note.utterances)
        #expect(!saved.export(.json).contains("confirmedVoiceExample"))
        #expect(!saved.utterances[1].edited && app.knownVoices.isEmpty)
        #expect(throws: Workspace.WorkflowError.self) { try app.commitGrouping(note, replacing: note) }
        #expect(try vault.load().meetings.first?.utterances == saved.utterances)
    }

    @Test func confirmingAClickedTurnUsesThatExcerptNotTheLongestOne() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Test", origin: .room)
        note.tracks = [.microphone]
        let p = note.addSpeaker()
        let clicked = Utterance(speaker: p, start: 0, end: 4, text: "Clicked", track: .microphone)
        note.utterances = [clicked, Utterance(speaker: p, start: 9, end: 19, text: "Long", track: .microphone)]
        try #require(app.insert(note))
        #expect(EnrollmentClip.example(in: note, speaker: p, preview: clicked.id)?.range == 0..<4)
        try app.confirmSpeaker(note.speakers[0], in: note, name: "A", preview: clicked.id, meetingOnly: true)
        let saved = try #require(app.meeting(note.id))
        #expect(saved.confirmedVoiceExamples == [clicked.id])
        #expect(saved.meetingVoiceSamples == nil)
        #expect(app.knownVoices.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local" &&
                      ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil))
    func oneMeetingSampleWorksAloneCachesAndNeverTeachesTheDirectory() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.installed = [.turnReview]
        app.preferences.matchVoices = false
        var note = Meeting(title: "Test", origin: .imported)
        note.localOnly = true
        note.tracks = [.imported]
        let a = note.addSpeaker(name: "A"), other = note.addSpeaker(name: "A")
        let unknown = note.addSpeaker(), noise = note.addSpeaker()
        note.speakers[3].isNoise = true
        for (i, speaker) in [a,unknown,unknown,unknown,other,noise,unknown,unknown].enumerated() {
            let start = Double(i * 4)
            note.utterances.append(Utterance(speaker: speaker, start: start, end: start + 4,
                                              text: "Sample", track: .imported))
        }
        note.duration = 32
        note.utterances[2].edited = true
        note.utterances[3].overlap = true
        note.confirmedVoiceExamples = [note.utterances[6].id]
        note.utterances[7].reviewedSpeaker = unknown
        note.voiceChecks = [VoiceCheck(line: note.utterances[4], contact: UUID(), primary: 0.8, verifier: 0.7)]
        note.recap.items = [RecapItem(kind: .action, body: "Test", owner: unknown, citation: note.utterances[1].id)]
        try #require(app.insert(note))
        app.destination = .meeting(note.id)
        let audio = vault.audio(.imported, for: note.id)
        let url = vault.root.appending(path: "sample.caf")
        try await Self.synthesize("Today we will discuss the project budget, the next meeting date and the delivery schedule.", to: url)
        let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let file = try AudioFiles.writableFile(audio)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384))
        for _ in 0..<8 {
            input.framePosition = 0
            var remaining: AVAudioFrameCount = 64_000
            while remaining > 0 {
                try input.read(into: pcm, frameCount: min(remaining, pcm.frameCapacity))
                try #require(pcm.frameLength > 0)
                try file.write(from: pcm)
                remaining -= pcm.frameLength
            }
        }
        file.close()
        let hash = SHA256.hash(data: try Data(contentsOf: audio))
        let selected: Set<UUID> = [note.utterances[0].id]
        app.selectMeetingVoices(note.id, samples: selected, replacing: [], targets: [a])
        await app.jobs[note.id]?.value
        let result = try #require(try vault.load().meetings.first)
        #expect(result.utterances.map(\.speaker) == [a,a,unknown,unknown,a,noise,unknown,unknown])
        #expect(result.voiceChecks?.isEmpty != false)
        #expect(result.recap.items.first?.owner == a)
        #expect(result.meetingVoiceSamples == selected && result.canUndoRegroup)
        #expect(app.meetingVoiceCache?.extracted == 3)
        #expect(try vault.loadVoices().isEmpty)
        app.restoreTranscript(note.id)
        let restored = try #require(app.meeting(note.id))
        #expect(restored.utterances == note.utterances && restored.recap == note.recap)
        #expect(restored.meetingVoiceSamples == selected)
        #expect(restored.voiceChecks == note.voiceChecks)
        app.selectMeetingVoices(note.id, samples: selected, replacing: selected, targets: [a])
        await app.jobs[note.id]?.value
        #expect(app.meetingVoiceCache?.extracted == 0)
        #expect(app.meeting(note.id)?.utterances == result.utterances)
        app.destination = .library
        #expect(app.meetingVoiceCache == nil)
        #expect(try SHA256.hash(data: Data(contentsOf: audio)) == hash)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local" &&
                      ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil))
    func addingOneVoiceRechecksBothNamedGroupsAndKeepsTheLastUndo() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.installed = [.turnReview]
        var note = Meeting(title: "Test", origin: .imported)
        note.localOnly = true
        note.tracks = [.imported]
        note.duration = 24
        let a = note.addSpeaker(name: "A"), b = note.addSpeaker(name: "B")
        for (i, speaker) in [a,b,a,b,a,b].enumerated() {
            let start = Double(i * 4)
            note.utterances.append(Utterance(speaker: speaker, start: start, end: start + 4,
                                              text: "Line \(i)", track: .imported))
        }
        let first = note.utterances[0].id, second = note.utterances[1].id
        note.meetingVoiceSamples = [first]
        note.utterances[4].edited = true
        note.confirmedVoiceExamples = [note.utterances[5].id]
        note.recap.items = [RecapItem(kind: .action, body: "First", owner: a, citation: note.utterances[2].id),
                            RecapItem(kind: .action, body: "Second", owner: b, citation: note.utterances[3].id)]
        note.previousRecap = note.recap
        try #require(app.insert(note))
        app.destination = .meeting(note.id)
        let file = try AudioFiles.writableFile(vault.audio(.imported, for: note.id))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384))
        var inputs: [AVAudioFile] = []
        for name in ["Samantha", "Daniel"] {
            let url = vault.root.appending(path: "\(name).caf")
            let text = "Today we will discuss the project budget, the next meeting date and the delivery schedule."
            try await Self.synthesize(text + " " + text, to: url, voice: name)
            let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
            try #require(input.length >= 64_000)
            inputs.append(input)
        }
        for index in [0,1,1,0,1,0] {
            let input = inputs[index]
            input.framePosition = 0
            var remaining: AVAudioFrameCount = 64_000
            while remaining > 0 {
                try input.read(into: pcm, frameCount: min(remaining, pcm.frameCapacity))
                try #require(pcm.frameLength > 0)
                try file.write(from: pcm)
                remaining -= pcm.frameLength
            }
        }
        file.close()
        app.selectMeetingVoices(note.id, samples: [second], replacing: [], targets: [b])
        await app.jobs[note.id]?.value
        let result = try #require(try vault.load().meetings.first)
        #expect(result.utterances.map(\.speaker) == [a,b,b,a,a,b])
        #expect(result.utterances.map(\.text) == note.utterances.map(\.text))
        #expect(result.recap.items.map(\.owner) == [b,a])
        #expect(result.previousRecap == result.recap)
        #expect(result.speakerChanges?.changed == 2 && result.canUndoRegroup)
        #expect(result.meetingVoiceSamples == [first,second])
        app.selectMeetingVoices(note.id, samples: [second], replacing: [second], targets: [b])
        await app.jobs[note.id]?.value
        #expect(app.meetingVoiceCache?.extracted == 0)
        app.meetings = try vault.load().meetings
        app.restoreTranscript(note.id)
        let restored = try #require(try vault.load().meetings.first)
        #expect(restored.utterances == note.utterances && restored.speakers == note.speakers)
        #expect(restored.recap == note.recap && restored.previousRecap == note.previousRecap)
        #expect(restored.meetingVoiceSamples == [first,second])
        #expect(restored.confirmedVoiceExamples == note.confirmedVoiceExamples)
        #expect(try vault.loadVoices().isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local" &&
                      ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil))
    func regroupTwoSyntheticVoicesAndUndoFromDisk() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.installed = [.speakers, .turnReview]
        app.preferences.matchVoices = true
        var note = Meeting(title: "Review", origin: .imported)
        note.tracks = [.imported]
        note.duration = 24
        let a = note.addSpeaker(name: "A"), b = note.addSpeaker(name: "B"), extra = note.addSpeaker()
        let reference = "We sent out the agenda last week. Today we need to discuss the project budget and confirm a date for the next meeting."
        let example = "I can join on Friday morning and send a copy of the updated schedule to the rest of the team by the end of the afternoon."
        for (i, speaker) in [a,b,a,extra].enumerated() {
            let start = Double(i * 6)
            note.utterances.append(Utterance(speaker: speaker, start: start, end: start + 6,
                text: i < 2 ? reference : example, track: .imported))
        }
        try #require(app.insert(note))
        let audio = vault.audio(.imported, for: note.id)
        let file = try AudioFiles.writableFile(audio)
        for (i, name) in ["Samantha","Daniel","Daniel","Samantha"].enumerated() {
            let url = vault.root.appending(path: "\(i).caf")
            let sentence = note.utterances[i].text
            try await Self.synthesize(sentence + " " + sentence, to: url, voice: name)
            let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384))
            var remaining: AVAudioFrameCount = 96_000
            while remaining > 0 {
                try input.read(into: pcm, frameCount: min(remaining, pcm.frameCapacity))
                try #require(pcm.frameLength > 0)
                try file.write(from: pcm)
                remaining -= pcm.frameLength
            }
        }
        file.close()
        let hash = SHA256.hash(data: try Data(contentsOf: audio))
        let clips = try [a,b].map { id in try #require(EnrollmentClip.example(in: note, speaker: id)) }
        let proof = try await EnrollmentClip.evidence(clips, note: note, vault: vault, enhanced: false, dual: true)
        var contacts = [KnownVoice(name: "A", vector: [1]), KnownVoice(name: "B", vector: [2])]
        for i in contacts.indices { contacts[i].attach(try #require(proof[clips[i].id]), at: 0) }
        app.knownVoices = contacts
        try vault.saveVoices(contacts)
        app.regroupVoices(note.id, selected: Set(contacts.map(\.id)))
        await app.jobs[note.id]?.value
        let result = try #require(try vault.load().meetings.first)
        #expect(result.utterances.map(\.speaker) == [a,b,b,a])
        #expect(result.canUndoRegroup && result.speakerChanges?.changed == 2)
        app.meetings = [result]
        app.restoreTranscript(note.id)
        let restored = try #require(try vault.load().meetings.first)
        #expect(restored.utterances == note.utterances && restored.speakers == note.speakers)
        #expect(try vault.loadVoices() == contacts)
        #expect(try SHA256.hash(data: Data(contentsOf: audio)) == hash)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local"))
    func recoverReferencesFromOriginalAndLegacySamples() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.installed = [.speakers]
        var note = Meeting(title: "Synthetic", origin: .imported)
        note.tracks = [.imported]
        let id = note.addSpeaker(name: "Alex")
        let line = Utterance(speaker: id, start: 0, end: 5, text: "test", track: .imported)
        note.utterances = [line]
        try #require(app.insert(note))
        let audio = vault.audio(.imported, for: note.id)
        try await Self.synthesize("Friday morning sounds good to me. I will send the updated calendar to everyone after this meeting. Thank you for your time.", to: audio)
        let rank = VoiceQuality.Rank(score: 86, issue: false, duplicate: false)
        let batch = try await EnrollmentBatch.prepare(EnrollmentRow.rows(note, contacts: []), note: note,
            voices: app.voices, vault: vault, enhanced: false, saveReference: false, ratings: [line.id: rank])
        try #require(try app.storeEnrollment(batch, source: note) == 1)
        let linked = try #require(app.knownVoices.first)
        try #require(linked.referenceMP3 == nil && linked.evidence?[0]?.line == line.id)
        #expect(try vault.loadVoices().first?.evidence?[0]?.rating == rank)
        let unranked = KnownVoice.Evidence(source: note.id, line: line.id, track: .imported, start: 0, seconds: 5, enhanced: false)
        let computed = await EnrollmentClip.rating(unranked, note: note, vault: vault, person: linked, directory: [linked])
        #expect(computed?.duplicate == false && (computed?.score ?? 0) > 0)
        app.meetings[0].rename(id, to: "Different person")
        let changed = try await app.fillVoiceReferences([linked.id]) { _,_ in }
        #expect(changed == 0 && app.knownVoices == [linked])
        app.meetings[0].rename(id, to: "Alex")
        var already = KnownVoice(name: "Other", vector: [1,0])
        already.referenceMP3 = Data([1,2,3])
        let unrelated = KnownVoice(name: "Alex", vector: Array(repeating: 0.02, count: 256))
        app.knownVoices = [linked, already, unrelated]
        let selected = Set(app.knownVoices.map(\.id))
        app.meetings[0].localOnly = true
        let blocked = try await app.fillVoiceReferences(selected) { _,_ in }
        #expect(blocked == 0 && app.knownVoices[0].referenceMP3 == nil)
        app.meetings[0].localOnly = false
        let count = try await app.fillVoiceReferences(selected) { _,_ in }
        #expect(count == 1)
        let saved = try vault.loadVoices()
        #expect(saved[0].referenceSample == 0 && saved[0].samples == linked.samples)
        #expect(saved[0].evidence?[0]?.rating == rank)
        #expect(saved[1] == already && saved[2] == unrelated)
        let bytes = try #require(saved[0].referenceMP3)
        let player = try AVAudioPlayer(data: bytes, fileTypeHint: AVFileType.mp3.rawValue)
        #expect(player.duration >= 3 && player.duration < 6.2)
        let noOp = try await app.fillVoiceReferences([linked.id]) { _,_ in }
        #expect(noOp == 0 && app.meeting(note.id)?.utterances == [line])
        var legacy = linked
        legacy.evidence = nil
        app.knownVoices = [legacy]
        let restored = try await app.fillVoiceReferences([linked.id]) { _,_ in }
        #expect(restored == 1)
        #expect(app.knownVoices.first?.evidence?[0]?.line == line.id)
        #expect(app.knownVoices.first?.referenceMP3 != nil)
        #expect(app.knownVoices.first?.evidence?[0]?.rating != nil)
        legacy.referenceMP3 = Data([3,2,1])
        app.knownVoices = [legacy]
        let links = try await app.fillVoiceReferences([linked.id], linksOnly: true) { _,_ in }
        #expect(links == 1 && app.knownVoices.first?.referenceMP3 == legacy.referenceMP3)
        #expect(app.knownVoices.first?.evidence?[0]?.rating?.duplicate == false)
        app.knownVoices = [linked]
        try FileManager.default.removeItem(at: audio)
        let missing = try await app.fillVoiceReferences([linked.id]) { _,_ in }
        #expect(missing == 0 && app.knownVoices == [linked])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local"))
    func playSwitchStopAndFinishSilentReferences() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AudioFiles.writableFile(url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try #require(buffer.int16ChannelData?[0])
        channel.update(repeating: 0, count: Int(buffer.frameLength))
        try file.write(from: buffer)
        file.close()
        var a = KnownVoice(name: "A", vector: [1])
        var b = KnownVoice(name: "B", vector: [2])
        a.referenceMP3 = try AudioCompression.reference(from: url, start: 0, duration: 3)
        b.referenceMP3 = a.referenceMP3
        let app = Workspace(demo: true)
        let player = app.referencePlayer
        defer { player.stop() }
        try player.toggle(a)
        #expect(player.contactID == a.id)
        try player.toggle(b)
        #expect(player.contactID == b.id)
        try player.toggle(b)
        #expect(player.contactID == nil)
        try player.toggle(b)
        app.handleSessionEvent(.init("com.apple.screenIsLocked"))
        #expect(player.contactID == nil)
        app.handleSessionEvent(.init("com.apple.screenIsUnlocked"))
        try player.toggle(a)
        let deadline = ContinuousClock.now + .seconds(6)
        while player.contactID != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(player.contactID == nil)
    }

    @Test func enrollmentRejectsAnOutlierEvenWhenItIsTheFirstClip() {
        var a = [Float](repeating: 0, count: 256)
        var b = a
        a[0] = 1
        b[1] = 1
        #expect(VoiceMatcher.consensus([b, a, a])?.indices == [1, 2])
        #expect(VoiceMatcher.consensus([a, b]) == nil)
        let profiles = [KnownVoice(name: "A", vector: a), KnownVoice(name: "B", vector: a)].voiceProfiles
        #expect(VoiceMatcher.matchSamples([a], profiles: profiles) == nil)
    }

    @Test func enrollmentClipsAndParticipantScopeRespectLabels() throws {
        var note = Meeting(title: "audio", origin: .imported)
        note.tracks = [.imported]
        let a = note.addSpeaker(name: "Alex")
        let b = note.addSpeaker(name: "Bo")
        note.speakers[1].isNoise = true
        let unknown = note.addSpeaker()
        for (who, start, end) in [(a, 0.0, 2.0), (a, 2.1, 4), (a, 6, 10), (b, 7, 11), (unknown, 13, 16)] {
            note.utterances.append(Utterance(speaker: who, start: start, end: end, text: "Test", track: .imported))
        }
        let alex = KnownVoice(name: "Alex", vector: [1])
        let bo = KnownVoice(name: "Bo", vector: [2])
        let contacts = [alex, bo]
        let rows = EnrollmentRow.rows(note, contacts: contacts)
        #expect(rows.count == 1)
        #expect(rows.first?.contact == alex.id && rows.first?.chosen.count == 1)
        #expect(rows.first?.chosen.first?.id == note.utterances.first?.id)
        var people = MeetingParticipants(selected: [alex.id], additional: " 丙，丁、丙")
        people.apply(to: &note, contacts: contacts)
        #expect(note.invitees == ["Alex", "丙", "丁"])
        #expect(note.matchingContacts(contacts) == [alex])
        #expect(!note.export(.json).contains(alex.id.uuidString))
        #expect(MeetingParticipants.from(note, contacts: contacts).selected == [alex.id])
        note.speakers[2].suggestVoice(alex, similarity: 0.9)
        people = .init(additional: "丙")
        people.apply(to: &note, contacts: contacts)
        #expect(note.speakers[2].suggestedName == nil && note.speakers[2].voiceSuggestion == nil)
        #expect(note.speakers[0].name == "Alex")
        #expect(note.matchingContacts(contacts).isEmpty)
        MeetingParticipants().apply(to: &note, contacts: contacts)
        #expect(note.matchingContacts(contacts) == contacts)
    }

    @Test func chineseAddressIsASuggestionEvenWithoutClustering() {
        var note = Meeting(title: "audio", origin: .imported)
        let a = note.addSpeaker(name: "小林")
        let b = note.addSpeaker()
        note.utterances = [
            Utterance(speaker: a, start: 0, end: 2, text: "小夏，你怎么看？", track: .imported),
            Utterance(speaker: b, start: 2, end: 4, text: "我觉得可以。", track: .imported)
        ]
        MeetingParticipants(additional: "小夏，小林").apply(to: &note, contacts: [])
        #expect(note.speakers[1].suggestedName == "小夏" && note.speakers[1].name.isEmpty)
        MeetingParticipants(additional: "小林").apply(to: &note, contacts: [])
        #expect(note.speakers[1].suggestedName == nil && note.speakers[0].name == "小林")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local" &&
                      ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil))
    func meetingSampleRefreshIsProvisionalUntilSavedInTheSameVersion() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Review", origin: .imported)
        note.tracks = [.imported]
        let old = note.addSpeaker(name: "Old")
        let text = "Today we will review the shipment and discuss the project budget and the delivery schedule. "
        for i in 0..<5 {
            let t = Double(i * 5)
            note.utterances.append(.init(speaker: old, start: t, end: t+5, text: text, track: .imported))
        }
        try #require(app.insert(note))
        try await Self.synthesize(String(repeating: text, count: 9), to: vault.audio(.imported, for: note.id))
        app.destination = .meeting(note.id)
        app.installed = [.speakers, .turnReview]
        app.startRecognition(note, scope: .init(contacts: [], local: []))
        let job = try #require(app.jobs[note.id])
        await job.value
        let report = try #require(app.recognition)
        let sample = try #require(report.representatives.first)
        let source = try #require(app.voiceAudit?.source)
        let update = try await report.refreshReview(in: source, samples: [sample.id: .init("Guest", contact: nil)],
                                                    answered: [sample.id], upcoming: [])
        #expect(update.matched > 0)
        #expect(app.meeting(note.id) == source && app.knownVoices.isEmpty)
        try app.submitAnswers(source, answers: [.init(clip: sample.clip, name: "Guest", contact: nil, enroll: false)])
        let save = try #require(app.jobs[note.id])
        await save.value
        let current = try #require(try vault.load().meetings.first)
        #expect(current.versionNumber == 2 && current.versions?.count == 1)
        #expect(current.utterances.map(\.text) == note.utterances.map(\.text))
        #expect(current.utterances.filter { $0.voiceReference?.meetingSample == true }.count == 1)
        #expect(app.pendingRecognition[note.id]?.0.assigned == update.matched + 1)
        #expect(app.pendingRecognition[note.id]?.0.representatives.isEmpty == true && app.knownVoices.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local" &&
                      ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil))
    func recognitionSessionPersistsOneVersionWithoutOldAssignments() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Review", origin: .imported)
        note.tracks = [.imported]
        let old = note.addSpeaker(name: "Old")
        let text = "Today we will review the shipment and discuss the project budget and the delivery schedule."
        note.utterances = [Utterance(speaker: old, start: 0, end: 4, text: text, track: .imported)]
        note.utterances.append(.init(speaker: old, start: 4.1, end: 4.4, text: "brief", track: .imported))
        note.speakers[0].isMixed = true
        try #require(app.insert(note))
        try await Self.synthesize(text, to: vault.audio(.imported, for: note.id))
        app.destination = .meeting(note.id)
        app.installed = [.speakers, .turnReview]
        app.startRecognition(note, scope: .init(contacts: [], local: [], guests: ["Guest"]))
        let job = try #require(app.jobs[note.id])
        await job.value
        let report = try #require(app.recognition)
        let prompt = try #require(report.prompts.first)
        #expect(report.people.isEmpty && report.checked == 1 && prompt.kind == .newVoice)
        let source = try #require(app.voiceAudit?.source)
        #expect(source.versionNumber == 2 && source.mixedIDs.isEmpty)
        try app.submitAnswers(source, answers: [.init(clip: prompt.clip, name: "Guest", contact: nil,
                                                        enroll: false, useSample: prompt.quality >= 60)])
        let save = try #require(app.jobs[note.id])
        await save.value
        let pending = app.pendingRecognition.removeValue(forKey: note.id)
        let (partial, enhanced) = try #require(pending)
        let firstSave = try #require(app.meeting(note.id))
        #expect(firstSave.versionNumber == 2 && partial.decisions.count == 1)
        let short = try #require(partial.prompts.first)
        #expect(short.kind == .insufficient)
        app.recognition = partial
        app.voiceAudit = VoiceAuditSession(source: firstSave, report: .empty, enhanced: enhanced)
        try app.submitAnswers(firstSave, answers: [.init(clip: short.clip, name: "", contact: nil, enroll: false,
                                                         noise: true, useSample: false)])
        let secondSave = try #require(app.jobs[note.id])
        await secondSave.value
        let current = try #require(try vault.load().meetings.first)
        #expect(current.versionNumber == 2 && current.versions?.count == 1)
        #expect(current.speakers.filter(\.isIndividual).map(\.name) == ["Guest"] && current.noiseIDs.count == 1)
        #expect(current.utterances.first?.text == text)
        #expect(app.pendingRecognition[note.id]?.0.prompts.isEmpty == true)
        #expect(app.knownVoices.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local"))
    func syntheticDirectoryRoundTrip() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "audio", origin: .imported)
        note.tracks = [.imported]
        let id = note.addSpeaker(name: "Alex")
        let text = "Friday morning sounds good to me. I will send the updated calendar to everyone after this meeting. Thank you for your time."
        note.utterances = [Utterance(speaker: id, start: 0, end: 5, text: text, track: .imported)]
        try #require(app.insert(note))
        let audio = vault.audio(.imported, for: note.id)
        try await Self.synthesize(text, to: audio)
        let dual = ProcessInfo.processInfo.environment["VOXWING_TEST_RUNTIME"] != nil
        let batch = try await EnrollmentBatch.prepare(EnrollmentRow.rows(note, contacts: []), note: note,
            voices: app.voices, vault: vault, enhanced: false, saveReference: true, dual: dual)
        #expect(try app.storeEnrollment(batch, source: note) == 1)
        let voices = try vault.loadVoices()
        #expect(voices.first?.samples.first?.count == 256)
        if dual {
            #expect(voices.first?.evidence?[0]?.ready == true)
            #expect(voices.first?.referenceSample == 0)
            let other = KnownVoice(name: "Other", vector: [1])
            var second = other
            let first = try #require(voices.first)
            var proof = try #require(first.evidence?[0])
            proof.primary = proof.primary?.map { -$0 }
            proof.verifier = proof.verifier?.map { -$0 }
            second.attach(proof, at: 0)
            var wrong = note
            wrong.rename(id, to: second.name)
            let reviewed = try await FileTranscriber(voices: app.voices).reviewVoices(wrong, vault: vault,
                contacts: [first, second], enhanced: false, dual: true, refreshing: true, progress: { _ in })
            #expect(reviewed.speakers == wrong.speakers && reviewed.checks.first?.contact == first.id)
            #expect(try vault.loadVoices() == voices)
        }
        #expect((voices.first?.referenceMP3?.count ?? 0) > 1000)
        #expect(app.meeting(note.id)?.utterances == note.utterances)
        note.speakers[0].name = ""
        let result = try await FileTranscriber(voices: app.voices).rematch(note, vault: vault, contacts: voices)
        #expect(result.count == 1 && result.speakers[0].suggestedName == "Alex")
        #expect(result.speakers[0].name.isEmpty)
        #expect(app.meeting(note.id)?.speakers.first?.name == "Alex")
    }

    @Test func contactsMigrateAndRequireDeliberateSampleSelection() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let person = KnownVoice(name: "Alex", vector: [Float](repeating: 0.1, count: 256))
        let legacy = try JSONDecoder().decode(KnownVoice.self, from: JSONEncoder().encode(person))
        #expect(legacy.samples == [person.vector] && legacy.referenceMP3 == nil)
        app.knownVoices = [legacy]
        let audio = Data("reference only".utf8)
        try app.enroll(name: "Alex", vector: [Float](repeating: 0.2, count: 256), contact: person.id, reference: audio)
        let loaded = try #require(try vault.loadVoices().first)
        #expect(loaded.id == person.id && loaded.samples.count == 2 && loaded.referenceMP3 == audio)
        #expect(app.knownVoices.voiceProfiles.map(\.id) == [person.id, person.id])
        var choice = CaptureChoice(mode: .live, writer: .codex, confirmed: true)
        #expect(try choice.plan(in: app.preferences, localOnly: false, contacts: [loaded])?.references.isEmpty == true)
        choice.referenceIDs = [person.id]
        #expect(try choice.plan(in: app.preferences, localOnly: false, contacts: [loaded])?.references == [loaded])
        #expect(throws: IntelligenceFailure.privacy) { _ = try choice.plan(in: app.preferences, localOnly: true, contacts: [loaded]) }
        try app.editVoice(loaded, name: "Avery", department: "Design", removeReference: true)
        let revised = try #require(try vault.loadVoices().first)
        #expect(revised.displayName == "Avery · Design" && revised.samples.count == 2 && revised.referenceMP3 == nil)
        #expect(throws: IntelligenceFailure.privacy) { _ = try choice.plan(in: app.preferences, localOnly: false, contacts: [revised]) }
    }

    @Test func knownVoicesPersistAcrossClipsAndAnonymousLabelsStayLocal() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let note = Meeting(title: "Room", origin: .room)
        try #require(app.insert(note))
        let live = LiveSession(id: note.id, app: nil, microphone: true, room: true)
        let person = KnownVoice(name: "Alex", vector: [])
        for offset in [0.0, 10.0] {
            let turns = try AudioTranscript.decode(#"{"segments":[{"speaker":"R1","start":0,"end":2,"text":"First"},{"speaker":"A","start":2,"end":4,"text":"Second"}]}"#,
                                                   range: offset..<(offset + 5), clip: 0, referenceCount: 1)
            app.acceptTurns(turns, source: .microphone, in: live, references: [person])
        }
        let captured = try #require(app.meeting(note.id))
        #expect(live.unresolved && captured.speakers.count == 3)
        #expect(captured.speakers.first?.suggestedName == "Alex" && captured.speakers.first?.name == "")
        #expect(captured.utterances[0].speaker == captured.utterances[2].speaker)
        #expect(captured.utterances[1].speaker != captured.utterances[3].speaker)
        #expect(!captured.export(.json).contains("Alex"))
    }

    @Test func removingAReferenceStopsLiveAndQueuedDelivery() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var person = KnownVoice(name: "Alex", vector: [1])
        person.referenceMP3 = Data([1])
        app.preferences.matchVoices = true
        app.knownVoices = [person]
        let choice = CaptureChoice(mode: .live, writer: .codex, confirmed: true, referenceIDs: [person.id])
        let plan = try #require(try choice.plan(in: app.preferences, localOnly: false, contacts: [person]))
        let live = LiveSession(id: UUID(), app: nil, microphone: true, room: true, plan: plan)
        let pending = LiveSession(id: UUID(), app: nil, microphone: true, room: true, plan: plan)
        app.session = live
        app.pendingVoiceSessions[pending.id] = pending
        #expect(live.delivering && pending.delivering)
        try app.editVoice(person, name: person.name, department: "", removeReference: true)
        #expect(!live.delivering && !pending.delivering)
    }

    @Test func conflictingMatchesAndUnmappedCodesStayAnonymous() throws {
        var note = Meeting(title: "Test", origin: .imported)
        let id = note.addSpeaker()
        note.speakers[0].suggestVoice(KnownVoice(name: "Alex", vector: []), similarity: nil)
        let line = Utterance(speaker: id, start: 0, end: 4, text: "Trial", track: .imported)
        note.utterances = [line]
        var local = note.speakers[0]
        local.suggestVoice(KnownVoice(name: "Other", vector: []), similarity: 0.9)
        var draft = TranscriptDraft(speakers: [local], utterances: [line], enrollmentVectors: [:])
        draft.reconcileSuggestions(from: note)
        #expect(draft.speakers.first?.suggestedName == nil)
        #expect(draft.speakers.first?.voiceSuggestion == nil)
        let raw = #"{"segments":[{"speaker":"R2","start":0,"end":1,"text":"First"},{"start":1,"end":2,"text":"Second"}]}"#
        let first = try AudioTranscript.decode(raw, range: 0..<3, clip: 0, referenceCount: 1)
        let second = try AudioTranscript.decode(raw, range: 3..<6, clip: 1, referenceCount: 1)
        let labels = (first + second).compactMap(\.speakerID)
        #expect(Set(labels).count == 4 && labels.allSatisfy { $0 > 0 })
    }

    @Test func changingBillingOrPayloadRequiresNewConfirmation() throws {
        var choice = ImportChoice(source: .codex, selected: [UUID()], confirmed: true)
        choice.source = .openAI
        #expect(choice.selected.isEmpty && !choice.confirmed && !choice.canImport && choice.usesAPI)
        #expect(throws: IntelligenceFailure.privacy) {
            _ = try choice.plan(in: Preferences(), contacts: [])
        }
        choice.confirmed = true
        #expect(choice.canImport)
        choice.selected = [UUID()]
        choice.confirmed = true
        #expect(choice.canImport)
        choice.source = .local
        #expect(!choice.usesAPI && !choice.sendsData && choice.canImport)
        choice.apiRecap = true
        #expect(!choice.canImport && choice.usesAPI && choice.sendsData)
        choice.confirmed = true
        choice.source = .codex
        #expect(!choice.confirmed && !choice.apiRecap)
        var api = Preferences()
        api.writer = .openAI
        #expect(api.endpoint.model == "gpt-6.3-astra" && api.endpoint.api == .responses && api.uploadKbps == 32)
        api.compressAudio = false
        #expect(api.uploadKbps == nil)
    }

    @Test func singleRecordingWaitsForAnImportChoiceBeforeStarting() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.hasBooted = true
        let file = vault.root.appending(path: "Meeting.MP4")
        app.importURLs([file])
        guard case .importRecording(let pending) = app.sheet else {
            Issue.record("Expected the shared import sheet")
            return
        }
        #expect(pending == file)
        var choice = ImportChoice()
        #expect(choice.source == .local && choice.canImport)
        choice.source = .codex
        #expect(!choice.canImport)
        app.confirmImport(file, choice: choice)
        #expect(app.meetings.isEmpty && app.jobs.isEmpty && app.sheet != nil)
        choice.confirmed = true
        choice.selected = [UUID()]
        #expect(!choice.canImport)
        choice.confirmed = true
        app.confirmImport(file, choice: choice)
        #expect(app.meetings.isEmpty && app.jobs.isEmpty && app.sheet != nil)
        choice.source = .local
        #expect(choice.selected.isEmpty && !choice.confirmed && choice.canImport)
        app.confirmImport(vault.root.appending(path: "Other.mp4"), choice: choice)
        #expect(app.meetings.isEmpty)
        choice.source = .codex
        #expect(!choice.canImport)
        app.sheet = nil
        choice.confirmed = true
        app.confirmImport(file, choice: choice)
        #expect(app.meetings.isEmpty && app.jobs.isEmpty)
    }

    @Test func localChoiceImportsOnceWithoutTheConfiguredCloudProvider() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.preferences.parakeet = true
        app.preferences.writer = .codex
        app.hasBooted = true
        let source = vault.root.appending(path: "Local.caf")
        let file = try AudioFiles.writableFile(source)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.int16ChannelData?[0].update(repeating: 0, count: 16_000)
        try file.write(from: buffer)
        file.close()
        app.importURLs([source])
        app.confirmImport(source, choice: ImportChoice())
        app.confirmImport(source, choice: ImportChoice())
        let id = try #require(app.selectedID)
        await app.jobs[id]?.value
        #expect(app.sheet == nil && app.meetings.count == 1)
        #expect(app.meeting(id)?.tracks == [.imported])
        #expect(app.meeting(id)?.state == .ready && app.meeting(id)?.utterances.isEmpty == true)
        #expect(app.preferences.writer == .codex)
    }

    @Test(arguments: [false, true])
    func mediaImportsUseSourceCreationDateAndRetainFromImport(batch: Bool) async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.hasBooted = true
        app.preferences.lifetime = .day
        app.preferences.workflow.shared.transcribe = .off
        app.preferences.workflow.shared.summarize = false
        app.preferences.workflow.shared.compress = .off
        let existing = Meeting(title: "Today", origin: .room)
        try #require(app.insert(existing))
        let older = Meeting(title: "Earlier text", origin: .imported, startedAt: Date(timeIntervalSince1970: 1_650_000_000))
        try #require(app.insert(older))
        let dates = [Date(timeIntervalSince1970: 1_700_000_123), Date(timeIntervalSince1970: 1_600_001_245)]
        var urls: [URL] = []
        for (index, created) in dates.prefix(batch ? 2 : 1).enumerated() {
            let url = vault.root.appending(path: "Record\(index).caf")
            let writer = try AudioFiles.writableFile(url)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 16000))
            pcm.frameLength = pcm.frameCapacity
            pcm.int16ChannelData?[0].update(repeating: 1, count: Int(pcm.frameLength))
            try writer.write(from: pcm)
            writer.close()
            try FileManager.default.setAttributes([.creationDate: created, .modificationDate: created.addingTimeInterval(1800)],
                                                  ofItemAtPath: url.path)
            let values = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            try #require(values.creationDate == created && values.contentModificationDate != created)
            urls.append(url)
        }
        let before = Date()
        app.importURLs(urls)
        if !batch { app.confirmImport(urls[0], choice: ImportChoice()) }
        for task in Array(app.jobs.values) { await task.value }
        let expected = ([existing.startedAt, older.startedAt] + Array(dates.prefix(urls.count))).sorted(by: >)
        #expect(app.visible.map(\.startedAt) == expected)
        let reloaded = try vault.load().meetings
        #expect(reloaded.map(\.startedAt) == expected)
        app.applyRetention()
        #expect(reloaded.first { $0.id == older.id }?.audioImportedAt == nil)
        for item in reloaded where item.id != existing.id && item.id != older.id {
            let importedAt = try #require(item.audioImportedAt)
            #expect(importedAt >= before && importedAt <= Date())
            #expect(!item.export(.json).contains("audioImportedAt"))
            #expect(app.meeting(item.id)?.tracks == [.imported])
            app.change(item.id) { $0.audioImportedAt = before.addingTimeInterval(-90_000) }
            app.applyRetention()
            #expect(app.meeting(item.id)?.tracks.isEmpty == true)
        }
        for file in urls { #expect(FileManager.default.fileExists(atPath: file.path)) }
    }

    @Test func textAndSubtitleImportsKeepTheirDirectPath() throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.hasBooted = true
        let text = vault.root.appending(path: "Notes.TXT")
        let subtitle = vault.root.appending(path: "Captions.srt")
        try "Test notes".write(to: text, atomically: true, encoding: .utf8)
        try "1\n00:00:01,000 --> 00:00:03,000\nTest captions\n".write(to: subtitle, atomically: true, encoding: .utf8)
        app.importURLs([text])
        #expect(app.sheet == nil && app.meetings.count == 1)
        app.importURLs([subtitle, text])
        #expect(app.sheet == nil && app.meetings.count == 3 && app.jobs.isEmpty)
    }

    @Test func previewOrdersOverlappingRequestsAndNeverWritesProvisionalText() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        let note = Meeting(title: "Test", origin: .imported)
        try #require(app.insert(note))
        let later = TranscriptClip(track: .imported, index: 1,
            lines: [VoiceLine(start: 31, end: 33, text: "Second", speakerID: -1)], isFinal: true)
        let partial = TranscriptClip(track: .imported, index: 0,
            lines: [VoiceLine(start: 1, end: 3, text: "Partial", speakerID: 1)], isFinal: false)
        let complete = TranscriptClip(track: .imported, index: 0,
            lines: [VoiceLine(start: 1, end: 3, text: "First", speakerID: 1)], isFinal: true)
        app.run(note.id, "Test") {
            let receive = try #require(app.startPreview(note, names: ["Alex"]))
            receive(later)
            receive(partial)
            for _ in 0..<100 where app.previews[note.id]?.rows.count != 2 { await Task.yield() }
            let preview = try #require(app.previews[note.id])
            #expect(preview.rows.map(\.line.text) == ["Partial", "Second"])
            #expect(preview.rows.last?.label == "Alex ?")
            preview.accept(complete)
            preview.accept(partial)
            #expect(preview.rows.map(\.line.text) == ["First", "Second"])
            #expect(app.meeting(note.id)?.utterances.isEmpty == true)
            #expect(try vault.load().meetings.first?.utterances.isEmpty == true)
            app.cancel(note.id)
            receive(later)
            await Task.yield()
            #expect(app.previews[note.id] == nil)
        }
        await app.jobs[note.id]?.value
        #expect(app.previews[note.id] == nil && app.busy[note.id] == nil)
    }

    @Test func importSendsEachClipOnceAndSummarizesOnlyText() async throws {
        let app = try scratch()
        let vault = try #require(app.vault)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        var note = Meeting(title: "Recording", origin: .imported)
        note.tracks = [.imported]
        note.duration = 32
        try #require(app.insert(note))
        let url = vault.audio(.imported, for: note.id)
        let file = try AudioFiles.writableFile(url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.int16ChannelData?[0].update(repeating: 12, count: 512_000)
        try file.write(from: buffer)
        file.close()
        var person = KnownVoice(name: "Private Contact", vector: [])
        person.department = "Private Dept"
        let calls = Mutex<[Bool]>([])
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "gpt-6.3-astra"), references: [person]) { rules, text, clip in
            calls.withLock { $0.append(clip != nil) }
            #expect(!(rules + text).contains("Private Contact") && !(rules + text).contains("Private Dept"))
            if clip != nil {
                #expect(rules.contains("R1"))
                return #"{"segments":[{"speaker":"R1","start":0,"end":1,"text":"Trial"}]}"#
            }
            Issue.record("Recap should use the selected API provider")
            throw ModelError.invalidResponse
        }
        let summary = NotebookIntelligence(config: .init(provider: .openAI, model: "test-recap", api: .responses)) { rules, text, clip in
            calls.withLock { $0.append(clip != nil) }
            #expect(clip == nil && text.contains("Trial"))
            #expect(!text.contains("Private Contact") && !text.contains("Private Dept"))
            #expect(rules.contains("explicit agreement") && rules.contains("Test focus"))
            return #"{"overview":"Summary","items":[]}"#
        }
        var options = Preferences()
        options.workflow.shared.summarize = true
        app.preferences.workflow.shared.summarize = true
        options.audioClipSeconds = 30
        options.template = .custom
        options.instructions = "Test focus"
        try await app.analyzeImport(note.id, options: options, engine: engine, recapEngine: summary)
        #expect(calls.withLock { $0 } == [true, true, false])
        let result = try #require(app.meeting(note.id))
        #expect(result.speakers.count == 1 && result.speakers.first?.suggestedName == person.name)
        #expect(result.utterances.map(\.start) == [0, 30])
        #expect(result.recap.overview == "Summary" && result.recap.generatedBy == "test-recap")
    }
}
