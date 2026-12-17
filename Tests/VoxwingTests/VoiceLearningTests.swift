import CryptoKit
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct VoiceLearningTests {
    private func voice(_ x: Float, _ y: Float) -> [Float] {
        [x, y] + Array(repeating: 0, count: 254)
    }

    @Test func supportedCorrectionRecoversWeakMatchWithoutChangingEnrollment() throws {
        var person = KnownVoice(name: "A", vector: voice(1, 0))
        person.referenceMP3 = Data([1, 2, 3])
        let original = person
        let source = UUID()
        let enrolled = [person].enrolledProfiles
        let query = [voice(0.6, 0.8)]
        #expect(VoiceMatcher.matchSamples(query, profiles: enrolled) == nil)
        let learned = person.learn(from: [voice(0.8, 0.6)], source: source, originals: enrolled)
        #expect(learned)
        let duplicateSource = person.learn(from: [voice(0.9, 0.3)], source: source, originals: enrolled)
        #expect(!duplicateSource)
        let duplicateVoice = person.learn(from: [voice(0.8, 0.6)], source: UUID(), originals: enrolled)
        #expect(!duplicateVoice)
        #expect([person].enrolledProfiles.count == 1)
        let result = VoiceMatcher.identify(query, supplemental: [], enrolled: enrolled, profiles: [person].voiceProfiles)
        #expect(result?.id == person.id)
        let data = try JSONEncoder().encode(person)
        var copy = try JSONDecoder().decode(KnownVoice.self, from: data)
        #expect(copy.corrections == person.corrections)
        copy.undoCorrection()
        #expect(copy == original)
        let old = try JSONEncoder().encode(original)
        #expect(try JSONDecoder().decode(KnownVoice.self, from: old).corrections == nil)
    }

    @Test func rejectConflictsAndShortOnlyEvidence() {
        var a = KnownVoice(name: "A", vector: voice(1, 0))
        let b = KnownVoice(name: "B", vector: voice(0, 1))
        let enrolled = [a, b].enrolledProfiles
        let ambiguous = a.learn(from: [voice(0.7, 0.7)], source: UUID(), originals: enrolled)
        #expect(!ambiguous)
        let conflict = a.learn(from: [b.vector], source: UUID(), originals: enrolled)
        #expect(!conflict)
        let invalid = a.learn(from: [[Float.nan]], source: UUID(), originals: enrolled)
        #expect(!invalid)
        let existing = a.learn(from: [a.vector], source: UUID(), originals: enrolled)
        #expect(!existing)
        #expect(VoiceMatcher.identify([], supplemental: [a.vector, a.vector], enrolled: enrolled, profiles: enrolled) == nil)
        #expect(VoiceMatcher.identify([voice(0.7, 0.7)], supplemental: [a.vector], enrolled: enrolled, profiles: enrolled) == nil)
        #expect(VoiceMatcher.identify([voice(-1, 0)], supplemental: [a.vector, a.vector], enrolled: enrolled, profiles: enrolled) == nil)
        let single = [a].enrolledProfiles
        #expect(VoiceMatcher.identify([voice(0.6, 0.8)], supplemental: [a.vector], enrolled: single, profiles: single)?.id == a.id)
        #expect(VoiceMatcher.identify([a.vector], supplemental: [b.vector], enrolled: enrolled, profiles: enrolled)?.id == a.id)
    }

    @Test func keepOneLearnedVoteAndAllowUndoOrReset() throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: home) }
        let vault = try NotebookVault(directory: home, key: SymmetricKey(size: .bits256))
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        let original = KnownVoice(name: "A", vector: voice(1, 0))
        var person = original
        for i in 1...9 {
            let accepted = person.learn(from: [voice(1, Float(i) / 10)], source: UUID(), originals: [original].enrolledProfiles)
            #expect(accepted)
        }
        #expect(person.corrections?.count == 6)
        #expect([person].voiceProfiles.count == 2)
        app.knownVoices = [person]
        try app.editVoice(person, name: "A", department: "", corrections: .undo)
        let undone = try #require(try vault.loadVoices().first)
        #expect(undone.corrections?.count == 5)
        try app.editVoice(undone, name: "A", department: "", corrections: .clear)
        #expect(try vault.loadVoices() == [original])
    }

    @Test func distinguishIdenticalNamesAndHonorPreferences() throws {
        let first = KnownVoice(name: "A", vector: voice(1, 0))
        let second = KnownVoice(name: "A", vector: voice(0, 1))
        #expect(VoiceLearning.contact(named: "A", selected: nil, in: [first, second]) == nil)
        #expect(VoiceLearning.contact(named: "A", selected: second.id, in: [first, second]) == second)
        #expect(VoiceLearning.contact(named: "A", selected: second.id, in: [first]) == nil)
        #expect(VoiceLearning.contact(named: " A ", selected: nil, in: [first]) == first)
        let app = Workspace(demo: false)
        defer { app.shutdown() }
        app.sessionGate = SessionGate(consoleReady: { true })
        app.installed.insert(.speakers)
        var note = Meeting(title: "A", origin: .room)
        note.tracks = [.microphone]
        app.preferences.matchVoices = true
        #expect(app.canLearnVoice(in: note))
        app.preferences.learnVoices = false
        #expect(!app.canLearnVoice(in: note))
        app.preferences.learnVoices = true
        note.localOnly = true
        #expect(!app.canLearnVoice(in: note))
        note.localOnly = false
        app.preferences.matchVoices = false
        #expect(!app.canLearnVoice(in: note))
    }

    @Test func correctionOnlyChangesDoNotCancelReferenceWork() throws {
        let app = Workspace(demo: false)
        defer { app.shutdown() }
        var person = KnownVoice(name: "A", vector: voice(1, 0))
        person.referenceMP3 = Data([1, 2, 3])
        app.knownVoices = [person]
        let job = UUID()
        app.run(job, "Reference") {}
        app.referenceJobs.insert(job)
        let task = try #require(app.jobs[job])
        let changed = person.learn(from: [voice(1, 0.4)], source: UUID(), originals: app.knownVoices.enrolledProfiles)
        #expect(changed)
        app.knownVoices = [person]
        #expect(!task.isCancelled)
        app.knownVoices[0].undoCorrection()
        #expect(!task.isCancelled)
        #expect(app.knownVoices.containsEnrollment(person))
        app.knownVoices[0].referenceMP3 = nil
        #expect(!app.knownVoices.containsEnrollment(person))
        #expect(task.isCancelled)
    }

    @Test func correctingNamesakesOrNoiseRetiresOnlyTheAffectedSpeech() throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: home) }
        let vault = try NotebookVault(directory: home, key: SymmetricKey(size: .bits256))
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        var note = Meeting(title: "A", origin: .room)
        let a = note.addSpeaker(name: "Same"), b = note.addSpeaker(name: "Same")
        let short = Utterance(speaker: a, start: 0, end: 1, text: "Hi", track: .microphone)
        let long = Utterance(speaker: a, start: 2, end: 9, text: "Test", track: .microphone)
        let other = Utterance(speaker: b, start: 11, end: 18, text: "Test", track: .microphone)
        note.utterances = [short, long, other]
        var first = KnownVoice(name: "Same", vector: voice(1, 0))
        var second = KnownVoice(name: "Same", vector: voice(0, 1))
        let refs = [first, second].enrolledProfiles
        first.learn(from: [voice(1, 0.1)], source: note.id, lines: [long.id], originals: refs)
        second.learn(from: [voice(0.2, 1)], source: note.id, lines: [other.id], originals: refs)
        app.knownVoices = [first, second]
        note.reassign(short.id, to: b)
        try #require(app.insert(note))
        app.retireLearning(in: note.id, lines: [short.id])
        #expect(app.knownVoices == [first, second])
        try app.confirmSpeaker(note.speakers[0], in: note, name: second.name, selected: second.id, learn: nil)
        #expect(app.knownVoices[0].corrections == nil)
        #expect(app.knownVoices[1] == second)
        app.markNoise(true, speakers: [b], in: try #require(app.meeting(note.id)))
        #expect(app.knownVoices[1].corrections == nil)
        #expect(try vault.loadVoices() == app.knownVoices)
    }

    @Test func sampleOnlyDisjointTurnsWithinOneTrack() throws {
        var note = Meeting(title: "A", origin: .imported)
        note.tracks = [.imported, .microphone]
        let a = note.addSpeaker(), b = note.addSpeaker()
        func line(_ who: String, _ start: Double, _ duration: Double, _ overlap: Bool = false,
                  track: AudioTrack = .imported) -> Utterance {
            Utterance(speaker: who, start: start, end: start + duration, text: "", track: track, overlap: overlap)
        }
        note.utterances = [line(a, 0, 4), line(a, 5, 2), line(b, 7, 2), line(a, 9, 2), line(b, 11, 2),
                           line(a, 13, 2), line(b, 15, 2), line(a, 17, 2, true), line(a, 19, 2, track: .microphone)]
        let items = VoiceProbe.candidates(in: note, for: [a, b])
        #expect(items.count == 2)
        #expect(items.allSatisfy { $0.speaker == a && $0.track == .imported })
        let supplemental = try #require(items.first { $0.ranges.count > 1 })
        #expect(supplemental.ranges.map { Int($0.lowerBound) } == [5, 9, 13])
        #expect(EnrollmentClip.candidates(in: note)[a]?.count == 1)
        #expect(VoiceProbe.candidates(in: note, for: [b]).isEmpty)
    }
}
