import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite
struct SpeakerActivityTests {
    @Test func shortTurnsRequireBothBoundariesUnlessTheWholeLineMatchesTheVocabulary() {
        let cases: [(String, Double, Bool)] = [
            ("可以！", 1.499, true), (" 可以。 ", 1.5, false), ("可以", 1.501, false),
            ("可， 以？", 0.7, true), ("供应商", 0.9, false), ("好，我来。", 0.6, false),
            ("OK!", 0.8, true), ("A4", 1.2, true), ("4A组", 0.3, false),
            ("[听不清]不是", 1.0, true), ("【听不清】没问题", 1.0, false),
            ("是的，是的！", 4.0, true), ("嗯，嗯，嗯", 1.5, true), ("［听不清］", 4.2, true),
            ("对对对", 1.0, false), ("好的", 0, false), ("是的", 1.5, true)
        ]
        for (text, seconds, expected) in cases {
            let turn = Utterance(speaker: "p1", start: 0, end: seconds, text: text, track: .imported)
            #expect(turn.isShortTurnCandidate == expected, "\(text) · \(seconds)")
        }
        let boundary = Utterance(speaker: "p1", start: 0.8, end: 2.3, text: "可以", track: .imported)
        #expect(!boundary.isShortTurnCandidate)
    }

    @Test func fastLongerReplyKeepsItsSpeakerInTheListAndExports() {
        var note = Meeting(title: "Fast", origin: .imported)
        note.tracks = [.imported]
        let id = note.addSpeaker(name: "Alex")
        note.utterances = [
            Utterance(speaker: id, start: 0, end: 0.9, text: "供应商的数据怎么来？", track: .imported),
            Utterance(speaker: id, start: 1, end: 1.8, text: "对啊。", track: .imported)
        ]
        let activity = SpeakerActivity(note)
        #expect(activity.count(.short) == 1 && activity.count(.voices) == 1)
        #expect(note.transcriptLines(matching: "", speaker: id).map(\.id) == [note.utterances[0].id])
        #expect(note.export(.text).contains("Alex: 供应商的数据怎么来？"))
        #expect(!note.export(.text).contains("Alex: 对啊。"))
        #expect(note.unconfirmedBriefVoiceIDs == Set(note.utterances.map(\.id)))
        #expect(note.speakerExamples[id] == nil)
    }

    @Test func longAcknowledgementsAreWholeTurnsAndStillRespectManualAttribution() {
        var note = Meeting(title: "Replies", origin: .imported)
        note.tracks = [.imported]
        let speaker = note.addSpeaker(name: "Alex")
        let short = ["哦。"," 嗯，嗯……","是的，是的！","[听不清]","好","【听不清】","嗯，［听不清］","嗯哦","好、好"]
        let normal = ["好，我来跟进。","不是的","听不清","好像是的","[听不清]明天交","哦不对","好不好？","对","……"]
        for (i, text) in (short + normal).enumerated() {
            let time = Double(i * 4)
            note.utterances.append(Utterance(speaker: speaker, start: time, end: time + 3, text: text, track: .imported))
        }
        let activity = SpeakerActivity(note)
        #expect(note.transcriptLines(matching: "", speaker: nil, activity: activity, group: .short).map(\.text) == short)
        #expect(note.transcriptLines(matching: "", speaker: speaker).map(\.text) == normal)
        #expect(Set(note.meetingVoiceChoices[speaker]?.map(\.text) ?? []) == Set(normal))
        #expect(note.utterances.map(\.text) == short + normal)
        let contact = UUID()
        note.voiceChecks = [0, short.count].map {
            VoiceCheck(line: note.utterances[$0], contact: contact, primary: 0.5, verifier: 0.4)
        }
        #expect(note.pendingVoiceChecks().map(\.id) == [note.utterances[short.count].id])
        #expect(note.voiceChecks?.count == 2)
        note.reassign(note.utterances[0].id, to: speaker)
        note.utterances[1].shortAttribution = .verified
        #expect(note.shortTurnIDs.count == short.count - 2)
        note.resetVoiceMatches()
        #expect(note.shortTurnIDs.count == short.count - 1)
        #expect(!note.shortTurnIDs.contains(note.utterances[0].id))
    }

    @Test func shortRepliesRemainInOrderWithoutInflatingPeople() throws {
        var note = Meeting(title: "Replies", origin: .room)
        note.tracks = [.microphone]
        let a = note.addSpeaker(name: "Alex")
        let b = note.addSpeaker()
        note.utterances = [
            Utterance(speaker: a, start: 0, end: 1.5, text: "Review", track: .microphone),
            Utterance(speaker: b, start: 2, end: 3.499, text: "可以", track: .microphone),
            Utterance(speaker: a, start: 4, end: 4.25, text: "等等", track: .microphone)
        ]
        let activity = SpeakerActivity(note)
        #expect(activity.count(.short) == 2)
        #expect(activity.members(.voices).map(\.id) == [a])
        #expect(activity.members(.short).isEmpty && activity.stats[a]?.turns == 1)
        #expect(note.transcriptLines(matching: "", speaker: nil) == note.utterances)
        #expect(note.transcriptLines(matching: "", speaker: a).map(\.text) == ["Review"])
        #expect(note.transcriptLines(matching: "Alex", speaker: nil).map(\.text) == ["Review"])
        #expect(note.transcriptLines(matching: "", speaker: nil, activity: activity, group: .short).map(\.text) == ["可以","等等"])
        #expect(!note.export(.text).contains("Alex: 等等") && !note.export(.srt).contains("Alex: 等等"))
        let yes = note.utterances[1].id, wait = note.utterances[2].id
        note.reassign(yes, to: a)
        note.reassign(wait, to: a)
        #expect(note.shortTurnIDs.isEmpty)
        #expect(SpeakerActivity(note).members(.voices).map(\.id) == [a])
        note.utterances[2].shortAttribution = .unassigned
        note.utterances[2].reviewedSpeaker = nil
        note.tracks = []
        let restored = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(note))
        #expect(restored.shortTurnIDs == [wait])
        #expect(restored.utterances[2].speaker == a)
    }

    @Test func manualEvidenceMixedNoiseAndSelfTakePrecedence() {
        var note = Meeting(title: "Replies", origin: .call)
        note.tracks = [.system, .microphone]
        for i in 0..<9 {
            let id = note.addSpeaker(isMe: i == 0)
            note.utterances.append(Utterance(speaker: id, start: Double(i), end: Double(i)+1,
                text: "OK", track: i == 0 ? .microphone : .system))
        }
        note.speakers[1].isMixed = true
        note.speakers[2].isNoise = true
        note.confirmedVoiceExamples = [note.utterances[3].id]
        note.meetingVoiceSamples = [note.utterances[4].id]
        note.utterances[5].edited = true
        note.utterances[6].reviewedSpeaker = "p7"
        note.utterances[7].shortAttribution = .verified
        #expect(note.shortTurnIDs == [note.utterances[8].id])
        #expect(note.speakerExamples["p9"] == nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exported = try? decoder.decode(Meeting.self, from: Data(note.export(.json).utf8))
        #expect(exported?.shortTurnIDs == note.shortTurnIDs)
        note.resetVoiceMatches()
        #expect(note.shortTurnIDs == Set(note.utterances.suffix(2).map(\.id)))
        note.transcriptClockStart = 34200
        #expect(note.shortTurnIDs.isEmpty)
    }

    private func writeLevels(_ levels: [Int16], to url: URL) throws {
        let file = try AudioFiles.writableFile(url)
        defer { file.close() }
        let block = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        let samples = try #require(block.int16ChannelData?[0])
        block.frameLength = 16_000
        for level in levels {
            for i in 0..<16_000 { samples[i] = i % 100 < 50 ? level : -level }
            try file.write(from: block)
        }
    }

    @Test func automaticNoiseRequiresSparseTextAndUniformlyQuietOriginalAudio() async throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        let key = SymmetricKey(size: .bits256)
        let vault = try NotebookVault(directory: path, key: key)
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        defer { app.shutdown(); try? FileManager.default.removeItem(at: path) }
        var note = Meeting(title: "Test", origin: .imported)
        note.tracks = [.imported, .microphone]
        note.duration = 36
        let main = note.addSpeaker(name: "Main")
        for second in [0, 3, 6] {
            note.utterances.append(Utterance(speaker: main, start: Double(second), end: Double(second + 3),
                                              text: "A normal sentence", track: .imported))
        }
        for i in 9..<21 {
            let speaker = note.addSpeaker()
            note.utterances.append(Utterance(speaker: speaker, start: Double(i), end: Double(i + 1),
                                              text: i == 12 ? String(repeating: "词", count: 17) : "嗯",
                                              track: i == 18 ? .microphone : .imported, overlap: i == 15))
        }
        let quiet = note.utterances[3].speaker
        note.speakers[3].name = "Named"
        note.speakers[5].suggestedName = "Possible"
        note.utterances[8].edited = true
        note.confirmedVoiceExamples = [note.utterances[10].id]
        note.utterances[11].reviewedSpeaker = note.utterances[11].speaker
        note.speakers[12].isMe = true
        note.utterances.append(Utterance(speaker: note.utterances[13].speaker, start: 21, end: 22, text: "Yes", track: .imported))
        note.recap.overview = "Existing recap"
        try #require(app.insert(note))
        var levels = Array(repeating: Int16(80), count: 36)
        for i in 0...8 { levels[i] = 6_000 }
        levels[10] = 4_000
        levels[21] = 4_000
        try writeLevels(levels, to: vault.audio(.imported, for: note.id))
        try writeLevels(Array(repeating: 50, count: 36), to: vault.audio(.microphone, for: note.id))
        let originals = try note.tracks.map { try Data(contentsOf: vault.audio($0, for: note.id)) }
        var options = app.preferences
        #expect(options.workflow.imported.detectNoise)
        options.workflow.imported.detectNoise = false
        #expect(try await app.classifyBackgroundNoise(note.id, settings: options) == 0)
        options.workflow.imported.detectNoise = true
        options.workflow.imported.transcribe = .off
        #expect(!options.detectsNoise(for: note))
        #expect(try await app.classifyBackgroundNoise(note.id, settings: options) == 0)
        #expect(try await app.classifyBackgroundNoise(note.id) == 1)
        let saved = try #require(try vault.load().meetings.first)
        #expect(saved.noiseIDs == [quiet])
        #expect(saved.speaker(quiet)?.automaticNoiseGapDB == 37)
        #expect(saved.utterances == note.utterances && saved.recap == note.recap)
        #expect(saved.recapSource.utterances.count == saved.utterances.count - 1)
        #expect(Set(saved.tracks) == Set(note.tracks))
        let after = try note.tracks.map { try Data(contentsOf: vault.audio($0, for: note.id)) }
        #expect(after == originals)
        app.markNoise(false, speakers: [quiet], in: saved)
        let restored = try #require(try vault.load().meetings.first)
        #expect(restored.noiseIDs.isEmpty && restored.speaker(quiet)?.canDetectNoise == false)
        #expect(try await BackgroundNoise.detect(restored, vault: vault, directory: []).isEmpty)
        var legacy = note
        legacy.speakers[1].isNoise = true
        legacy.speakers[1].restoreFromNoise()
        #expect(!legacy.speakers[1].canDetectNoise)
        #expect(try await BackgroundNoise.detect(legacy, vault: vault, directory: []).isEmpty)
    }

    @Test func quietRecordingAndBriefLoudWordAreNotBackground() async throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let vault = try NotebookVault(directory: path, key: SymmetricKey(size: .bits256))
        var note = Meeting(title: "Quiet", origin: .room)
        note.tracks = [.microphone]
        let main = note.addSpeaker()
        let brief = note.addSpeaker()
        for t in [0.0, 3, 6, 9] {
            note.utterances.append(Utterance(speaker: t < 9 ? main : brief, start: t, end: t+3, text: "OK", track: .microphone))
        }
        try vault.save(note)
        #expect(try await BackgroundNoise.detect(note, vault: vault, directory: []).isEmpty)
        try writeLevels(Array(repeating: 120, count: 12), to: vault.audio(.microphone, for: note.id))
        #expect(try await BackgroundNoise.detect(note, vault: vault, directory: []).isEmpty)
        var sparse = [Float](repeating: 0, count: 16_000 * 5)
        sparse.replaceSubrange(78_400..<80_000, with: repeatElement(0.15, count: 1600))
        #expect(try #require(BackgroundNoise.loudest(sparse)) > -20)
    }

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

    @Test func mixedGroupsKeepTurnsAndSamplesWithoutRepresentingOnePerson() throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: path) }
        let vault = try NotebookVault(directory: path, key: SymmetricKey(size: .bits256))
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        var note = Meeting(title: "Test", origin: .imported)
        note.tracks = [.imported]
        let id = note.addSpeaker(name: "Existing")
        let other = note.addSpeaker()
        note.utterances = [line(id, 4, "Review"), Utterance(speaker: id, start: 5, end: 9, text: "Different", track: .imported),
                           Utterance(speaker: other, start: 10, end: 11, text: "OK", track: .imported)]
        note.meetingVoiceSamples = [note.utterances[0].id]
        note.confirmedVoiceExamples = note.meetingVoiceSamples
        note.recap.overview = "Saved recap"
        try #require(app.insert(note))
        app.markMixed(true, speaker: note.speakers[0], in: note)
        var marked = try #require(try vault.load().meetings.first)
        let activity = SpeakerActivity(marked)
        #expect(activity.groups.contains(.mixed) && activity.members(.mixed).map(\.id) == [id])
        #expect(activity.count(.voices) == 1 && activity.count(.short) == 1 && activity.count(.noise) == 0)
        #expect(marked.transcriptLines(matching: "", speaker: nil) == note.utterances)
        #expect(marked.transcriptLines(matching: "", speaker: nil, activity: activity, group: .mixed).count == 2)
        #expect(marked.recapSource.utterances == note.utterances && marked.recap == note.recap)
        #expect(!marked.speakers[0].canDetectNoise && !marked.speakers[0].canAlignByVoice)
        #expect(marked.meetingVoiceChoices[id] == nil && EnrollmentClip.candidates(in: marked)[id] == nil)
        #expect(TurnReview.probes(marked, track: .imported).contains { $0.line.id == note.utterances[1].id })
        var copy = Meeting(title: "Edit", origin: .imported)
        copy.appendTranscript(marked, at: 0)
        #expect(copy.speakers[0].isMixed)
        marked.mergeSpeaker(id, into: other)
        #expect(marked.utterances == note.utterances)
        app.markMixed(false, speaker: marked.speakers[0], in: marked)
        #expect(app.meeting(note.id) == note)
    }

    @Test func mixedAndNoiseAreExclusiveAndOldRecordsStillDecode() throws {
        var speaker = Speaker(id: "p1", name: "", color: 0)
        let data = try JSONEncoder().encode(speaker)
        #expect(!String(decoding: data, as: UTF8.self).contains("markedMixed"))
        speaker = try JSONDecoder().decode(Speaker.self, from: data)
        #expect(!speaker.isMixed)
        speaker.markBackgroundNoise(gapDB: 20)
        speaker.isMixed = true
        #expect(speaker.isMixed && !speaker.isNoise && speaker.automaticNoiseGapDB == nil)
        #expect(!speaker.needsName && !speaker.canDetectNoise)
        speaker.isNoise = true
        #expect(speaker.isNoise && !speaker.isMixed)
    }

    @Test func refreshingOtherSpeakersKeepsMixedHintsUntilAnExplicitReset() {
        var note = Meeting(title: "Test", origin: .room)
        for i in 0..<2 {
            note.addSpeaker()
            note.speakers[i].suggestVoice(KnownVoice(name: "Person \(i)", vector: [1,0]), similarity: 0.8)
        }
        note.speakers[0].isMixed = true
        note.resetVoiceMatches(keepingMixedHints: true)
        #expect(note.speakers[0].suggestedName == "Person 0" && note.speakers[1].suggestedName == nil)
        note.resetVoiceMatches()
        #expect(note.speakers[0].suggestedName == nil)
    }

    @Test func denseAudioRecapKeepsLaterMixedCitationsWithoutResendingAudio() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeLevels([5000, 5000], to: url)
        var note = Meeting(title: "Test", origin: .imported)
        let group = note.addSpeaker()
        note.speakers[0].isMixed = true
        note.utterances = [line(group, 1, String(repeating: "a", count: 8970)),
            Utterance(speaker: group, start: 1, end: 2, text: "Last assignment", track: .imported)]
        let engine = NotebookIntelligence(config: .init(provider: .localCompatible, model: "fixture")) { rules, input, audio in
            #expect(rules.contains("Mixed group codes in this meeting: p1"))
            if audio != nil {
                #expect(input.contains("1 p1 00:00 [mixed]") && !input.contains("Last assignment"))
                return #"{"overview":"Start","items":[]}"#
            }
            if rules.contains("Combine all sections") {
                #expect(input.contains("line=2 owner=p1") && input.contains("[mixed] source=p1"))
            } else {
                #expect(input.contains("2 p1 00:01 [mixed] Last assignment"))
            }
            return #"{"overview":"End","items":[{"kind":"action","line":2,"owner":"p1","body":"Send"}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .audio), audio: [url])
        #expect(recap.items.first?.citation == note.utterances.last?.id)
        #expect(recap.items.first?.owner == group)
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
