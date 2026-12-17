import CryptoKit
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite
struct SpeakerActivityTests {
    private func line(_ id: String, _ seconds: Double, _ text: String = "Yes") -> Utterance {
        Utterance(speaker: id, start: 0, end: seconds, text: text, track: .imported)
    }

    @Test func shortTurnsAreOnlyAViewFilter() {
        var note = Meeting(title: "Planning", origin: .imported)
        let host = note.addSpeaker()
        let long = note.addSpeaker()
        let brief = note.addSpeaker(name: "Lee")
        note.utterances = [line(host, 1), line(brief, 7, "One"), line(long, 15), line(host, 1),
                           line(brief, 7.99, "Two"), line(host, 1)]
        let split = SpeakerActivity(note)
        #expect(split.count(.voices) == 3)
        #expect(split.members(.main).map(\.id) == [host, long])
        #expect(split.members(.brief).map(\.id) == [brief])
        #expect(split.batchCandidates.isEmpty)
        #expect(note.transcriptLines(matching: "lee", speaker: nil, activity: split, group: .brief).map(\.text) == ["One", "Two"])
        #expect(note.transcriptLines(matching: "", speaker: brief, activity: split, group: .main).isEmpty)
        #expect(note.transcriptLines(matching: "two", speaker: brief, activity: split, group: .brief) == [note.utterances[4]])
        #expect(note.recapSource.utterances == note.utterances)
        note.utterances[4].end = 8
        #expect(SpeakerActivity(note).count(.brief) == 0)
        #expect(SpeakerActivity(note).resolved(.brief) == .voices)
    }

    @Test func clockOnlyAndUntimedImportsDoNotCountPausesAsSpeech() throws {
        let body = "小林\n10:32:26\n好的。\n小周\n10:42:35\n" + String(repeating: "长", count: 81)
        var note = try TextImport.parse(body, title: "Test", extension: "txt")
        let activity = SpeakerActivity(note)
        #expect(activity.members(.brief).map(\.name) == ["小林"])
        #expect(activity.members(.main).map(\.name) == ["小周"])
        note.transcriptClockStart = nil
        note.utterances[0].end = 0
        note.utterances[0].text = String(repeating: "a", count: 80)
        #expect(SpeakerActivity(note).count(.brief) == 1)
        #expect(SpeakerActivity(note, preview: true).groups == [.voices])
        note.state = .recording
        #expect(SpeakerActivity(note).stats.isEmpty)
    }

    @Test func manualMarksSurviveRestartAndRecoveryWithoutChangingTheOriginal() throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let key = SymmetricKey(size: .bits256)
        let app = Workspace(demo: false)
        app.vault = try NotebookVault(directory: path, key: key)
        app.sessionGate = SessionGate(consoleReady: { true })
        var note = Meeting(title: "Test", origin: .imported)
        let host = note.addSpeaker(name: "Lin")
        let noise = note.addSpeaker()
        note.utterances = [line(noise, 22, "Background"), line(host, 2, "One")]
        note.recap.overview = "Saved recap"
        let second = Meeting(title: "Other meeting", origin: .room)
        try #require(app.insert(note))
        try #require(app.insert(second))
        app.markNoise(true, speakers: [noise], in: note)
        let vault = try NotebookVault(directory: path, key: key)
        let loaded = try vault.load().meetings
        let saved = try #require(loaded.first { $0.id == note.id })
        #expect(loaded.first { $0.id == second.id }?.noiseIDs.isEmpty == true)
        #expect(saved.noiseIDs == [noise])
        #expect(saved.speaker(noise)?.needsName == false)
        #expect(saved.utterances == note.utterances && saved.recap == note.recap)
        #expect(saved.export(.text) == note.export(.text))
        let split = SpeakerActivity(saved)
        #expect(split.revealing(noise, from: .voices) == .noise)
        #expect(split.revealing(host, from: .noise) == .voices)
        #expect(saved.transcriptLines(matching: "", speaker: nil, activity: split) == [note.utterances[1]])
        #expect(saved.transcriptLines(matching: "", speaker: nil, activity: split, group: .noise) == [note.utterances[0]])
        #expect(saved.transcriptLines(matching: "", speaker: nil, activity: split, group: .all) == note.utterances)
        var copy = saved
        copy.mergeSpeaker(noise, into: host)
        copy.mergeSpeaker(host, into: noise)
        #expect(copy == saved)
        copy.prepareForNewTranscript()
        copy.speakers = []
        copy.restoreTranscript()
        #expect(copy.noiseIDs == [noise])
        app.markNoise(false, speakers: [noise], in: saved)
        #expect(app.meeting(note.id)?.speakers == note.speakers)
        #expect(try vault.load().meetings.first { $0.id == note.id }?.noiseIDs.isEmpty == true)
    }

    @Test func batchOnlyIncludesUnreviewedShortAnonymousLabels() throws {
        var note = Meeting(title: "Test", origin: .room)
        for _ in 0..<7 { note.utterances.append(line(note.addSpeaker(), 2)) }
        note.speakers[1].isMe = true
        note.speakers[2].suggestedName = "Maya"
        note.speakers[3].name = "Lee"
        note.utterances[4].edited = true
        note.speakers[5].isNoise = true
        note.utterances[6].end = 50
        #expect(SpeakerActivity(note).batchCandidates == ["p1"])
        let old = try JSONDecoder().decode(Speaker.self, from: Data(#"{"id":"p1","name":"","color":0,"isMe":false}"#.utf8))
        #expect(old.needsName && !old.isNoise)
    }

    @Test func manyBriefLabelsAndStaleBulkRequestsRemainReversible() throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let app = Workspace(demo: false)
        app.vault = try NotebookVault(directory: path, key: SymmetricKey(size: .bits256))
        app.sessionGate = SessionGate(consoleReady: { true })
        var note = Meeting(title: "Test", origin: .imported)
        for _ in 0..<116 { note.utterances.append(line(note.addSpeaker(), 1)) }
        let allBrief = SpeakerActivity(note)
        #expect(allBrief.groups.contains(.brief))
        try #require(app.insert(note))
        let ids = Set(allBrief.batchCandidates)
        #expect(ids.count == 116)
        app.change(note.id) { $0.rename("p1", to: "Lee") }
        app.markNoise(true, speakers: ids, in: note)
        let named = try #require(app.meeting(note.id))
        #expect(named.noiseIDs.isEmpty)
        app.markNoise(true, speakers: Set(SpeakerActivity(named).batchCandidates), in: named)
        let marked = try #require(app.meeting(note.id))
        #expect(marked.noiseIDs.count == 115)
        #expect(marked.transcriptLines(matching: "", speaker: nil) == [note.utterances[0]])
        app.markNoise(false, speakers: marked.noiseIDs, in: marked)
        #expect(app.meeting(note.id) == named)
    }

    @Test func modelAndLocalRecapsIgnoreNoiseAndKeepOriginalCitations() async throws {
        var note = Meeting(title: "Test", origin: .room)
        let noise = note.addSpeaker()
        let host = note.addSpeaker()
        note.utterances = [line(noise, 2, "我来提交背景测试"), line(host, 1, "我来整理评审记录 [[p1]]")]
        note.speakers[0].isNoise = true
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { _, input, audio in
            #expect(audio == nil)
            #expect(!input.contains("背景测试") && input.contains("整理评审记录"))
            return #"{"overview":"[[p1]] [[p2]]","items":[{"kind":"action","body":"[[p1]] Review","owner":"p2","line":1}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .transcript))
        #expect(!recap.overview.contains("[[p1]]") && recap.overview.contains("[[p2]]"))
        for result in [recap, LocalExtract.recap(for: note)] {
            #expect(!result.overview.contains("[[p1]]"))
            #expect(result.items.first?.body.contains("[[p1]]") == false)
            #expect(result.items.count == 1)
            #expect(result.items.first?.citation == note.utterances[1].id)
            #expect(result.items.first?.owner == host)
        }
        note.speakers[1].isNoise = true
        #expect(note.recapSource.utterances.isEmpty)
        #expect(SpeakerActivity(note).groups.contains(.noise))
        #expect(LocalExtract.recap(for: note).isEmpty)
        await #expect(throws: IntelligenceFailure.noContent) {
            _ = try await engine.summarize(note, options: .init(mode: .transcript))
        }
    }
}
