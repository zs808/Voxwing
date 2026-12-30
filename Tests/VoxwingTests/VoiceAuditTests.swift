import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct VoiceAuditTests {
    private func example() -> (Meeting, VoiceAudit) {
        var source = Meeting(title: "Review", origin: .room)
        source.tracks = [.microphone]
        source.duration = 36
        let a = source.addSpeaker(name: "A"), c = source.addSpeaker(name: "C")
        for (i, speaker) in [a, a, c, a, a, c].enumerated() {
            source.utterances.append(Utterance(speaker: speaker, start: Double(i * 6), end: Double(i * 6 + 5),
                                              text: "Test \(i)", track: .microphone))
        }
        let clips = source.utterances.map { VoiceAudit.Clip(line: $0, range: $0.start..<($0.start+4)) }
        source.confirmedVoiceExamples = [clips[0].id]
        source.meetingVoiceSamples = [clips[2].id]
        let conflicts = [1, 3].map { VoiceAudit.Comparison(original: clips[0], sample: clips[$0], alternate: clips[2]) }
        let control = VoiceAudit.Comparison(original: clips[0], sample: clips[4], alternate: nil)
        return (source, VoiceAudit(checked: 4, eligible: 4, references: 2, conflicts: conflicts, controls: [control]))
    }

    @Test func reviewAdvancesAcrossGroupsAndReturnsToSkippedTurns() {
        let (_, report) = example()
        var queue = VoiceAuditQueue(report)
        let first = report.conflicts[0].id, second = report.conflicts[1].id, last = report.controls[0].id
        queue.move(1)
        queue.choose(.assignAlternate, for: second)
        #expect(queue.rows[queue.index].id == last)
        queue.choose(.keep, for: second)
        queue.choose(.assignAlternate, for: last)
        #expect(queue.decisions == [second: .assignAlternate])
        queue.choose(.flag(.overlap), for: last)
        #expect(queue.index == 0)
        #expect(!queue.complete)
        queue.choose(.keep, for: first)
        #expect(queue.complete)
        queue.move(1)
        queue.choose(.keep, for: second)
        #expect(queue.decisions == [first: .keep, second: .keep, last: .flag(.overlap)])
    }

    @Test func flagsDoNotReassignOrTeach() throws {
        let (note, report) = example()
        let line = note.utterances[1]
        for issue in [Utterance.VoiceIssue.different, .overlap, .exchange, .unclear] {
            let next = try #require(report.applying([line.id: .flag(issue)], to: note, directory: [], timelines: [:]))
            #expect(next.utterances[1].voiceIssue == issue)
            #expect(next.utterances.map(\.speaker) == note.utterances.map(\.speaker))
            #expect(next.utterances.map(\.text) == note.utterances.map(\.text))
            #expect(!VoiceAudit.candidates(next).contains { $0.id == line.id })
            #expect(EnrollmentClip.example(in: next, speaker: line.speaker, preview: line.id) == nil)
            #expect(EnrollmentClip.candidates(in: next)[line.speaker]?.contains { $0.id == line.id } == false)
            #expect(VoiceRegrouping.protectedLines(next, directory: []).contains(line.id))
        }
    }

    @Test func onlyOfferedUnprotectedTurnsCanBeChanged() {
        var (note, report) = example()
        let line = note.utterances[1], ctrl = note.utterances[4]
        #expect(report.applying([ctrl.id: .assignAlternate], to: note, directory: [], timelines: [:]) == nil)
        #expect(report.applying([line.id: .keep, UUID(): .keep], to: note, directory: [], timelines: [:]) == nil)
        note.confirmedVoiceExamples?.insert(line.id)
        #expect(report.applying([line.id: .assignAlternate], to: note, directory: [], timelines: [:]) == nil)
        note.confirmedVoiceExamples = nil
        note.utterances[1].edited = true
        #expect(report.applying([line.id: .assignAlternate], to: note, directory: [], timelines: [:]) == nil)
    }

    @Test(arguments: [true, false]) func saveAutomaticallyStartsOneLocalPassAndKeepsManualDecisions(cancel: Bool) async throws {
        var (note, report) = example()
        note.confirmedVoiceExamples = nil
        note.meetingVoiceSamples = nil
        let app = Workspace(demo: false)
        app.sessionGate = SessionGate(consoleReady: { true })
        let vault = try NotebookVault(directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                      key: SymmetricKey(size: .bits256))
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.vault = vault
        app.installed = [.turnReview, .speakers]
        app.meetings = [note]
        let review = VoiceAuditSession(source: note, report: report, enhanced: false)
        app.voiceAudit = review
        let id = note.utterances[1].id
        try app.saveAudit(review, decisions: [id: cancel ? .keep : .flag(.exchange)])
        let job = try #require(app.jobs[note.id])
        let saved = try #require(try vault.load().meetings.first)
        #expect(saved.canUndoAudit && saved.auditRematch == nil)
        if cancel { app.cancel(note.id) }
        await job.value
        let committed = try #require(try vault.load().meetings.first)
        if cancel {
            #expect(committed.utterances[1].reviewedSpeaker == note.utterances[1].speaker)
            #expect(committed.auditRematch == nil)
        } else {
            #expect(committed.auditRematch?.checked == 0 && committed.auditRematch?.uncertain.contains(id) == true)
            #expect(committed.utterances[1].voiceIssue == .exchange)
        }
        #expect(app.jobs[note.id] == nil && app.knownVoices.isEmpty)
        #expect(committed.recap == note.recap)
        app.restoreTranscript(note.id)
        #expect(try vault.load().meetings.first?.utterances == note.utterances)
    }

    @Test func diskUndoDropsOnlyAppliedDecisionsAndKeepsSubsequentEdits() throws {
        let (note, report) = example()
        let app = Workspace(demo: false)
        app.sessionGate = SessionGate(consoleReady: { true })
        let vault = try NotebookVault(directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                      key: SymmetricKey(size: .bits256))
        defer { app.shutdown(); try? FileManager.default.removeItem(at: vault.root) }
        app.vault = vault
        let session = VoiceAuditSession(source: note, report: report, enhanced: false)
        app.voiceAudit = session
        let lines = note.utterances
        let changes: [UUID: VoiceAudit.Decision] = [lines[1].id: .assignAlternate, lines[3].id: .flag(.exchange),
                                                     lines[4].id: .keep]
        var newer = note
        newer.title = "Updated"
        app.meetings = [newer]
        #expect(throws: (any Error).self) { try app.saveAudit(session, decisions: changes) }
        #expect(app.meetings == [newer])
        app.meetings = [note]
        try app.saveAudit(session, decisions: changes)
        #expect(app.voiceAudit == nil)
        app.meetings = try vault.load().meetings
        let next = try #require(app.meetings.first)
        #expect(next.canUndoAudit)
        #expect(next.utterances[1].speaker == lines[2].speaker)
        #expect(next.utterances[1].reviewedSpeaker == lines[2].speaker)
        #expect(next.utterances[3].voiceIssue == .exchange)
        #expect(next.utterances[4].reviewedSpeaker == lines[0].speaker)
        #expect(next.utterances[5] == lines[5])
        #expect(next.confirmedVoiceExamples == note.confirmedVoiceExamples)
        #expect(next.meetingVoiceSamples == note.meetingVoiceSamples)
        app.meetings[0].reassign(lines[5].id, to: lines[0].speaker)
        app.restoreTranscript(note.id)
        let restored = try #require(try vault.load().meetings.first)
        #expect(!restored.canUndoAudit)
        #expect(restored.utterances.prefix(5) == lines.prefix(5))
        #expect(restored.utterances[5].speaker == lines[0].speaker)
    }

    @Test func undoKeepsTextCorrectionsAndRecapWork() throws {
        var (note, report) = example()
        let line = note.utterances[1]
        note.recap.items = [RecapItem(kind: .action, body: "Original", owner: line.speaker, citation: line.id)]
        note.previousRecap = note.recap
        note.previousRecap?.items[0].owner = note.utterances[2].speaker
        var next = try #require(report.applying([line.id: .assignAlternate, note.utterances[3].id: .flag(.overlap)],
                                                to: note, directory: [], timelines: [:]))
        #expect(next.recap.items[0].owner == note.utterances[2].speaker)
        next.utterances[1].text = "Corrected"
        next.utterances[3].text = "Corrected too"
        next.utterances[3].edited = true
        next.recap.items[0].done = true
        let added = RecapItem(kind: .decision, body: "New decision", owner: note.utterances[2].speaker, citation: line.id)
        next.recap.items.append(added)
        next.restoreTranscript()
        #expect(next.recap.items.count == 2 && next.recap.items.last == added)
        #expect(next.recap.items[0].done && next.recap.items[0].owner == line.speaker)
        #expect(next.previousRecap == note.previousRecap)
        #expect(next.utterances[1].text == "Corrected" && next.utterances[1].edited)
        #expect(next.utterances[1].speaker == line.speaker)
        #expect(next.utterances[3].voiceIssue == nil && next.utterances[3].text == "Corrected too")
    }

    @Test func trimmedSpeechRespectsNeighbors() throws {
        var (note, _) = example()
        note.utterances[0].end = 7
        note.utterances[2].start = 10
        note.utterances[3].overlap = true
        let rows = VoiceAudit.candidates(note)
        let sample = try #require(rows.first { $0.id == note.utterances[1].id })
        #expect(sample.range.lowerBound > 7 && sample.range.upperBound < 10)
        #expect(!rows.contains { $0.id == note.utterances[3].id })
    }

    @Test func splitPlaybackUsesOriginalTimeAndProducesAudibleWAV() async throws {
        let (note, _) = example()
        let vault = try NotebookVault(directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                      key: SymmetricKey(size: .bits256))
        defer { try? FileManager.default.removeItem(at: vault.root) }
        try vault.save(note)
        let tail = try RecordingEdit.split(note, at: 6, first: "One", second: "Two")[1]
        let row = try #require(tail.utterances.first)
        let clip = VoiceAudit.Clip(line: row, range: 0.5..<3.5)
        let source = try #require(VoiceAudit.location(tail, clip: clip))
        #expect(source.id == note.id && source.shift == 6)
        for rate in [16000, 44100, 48000] {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
            let frames = AVAudioFrameCount(rate * 10)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            pcm.frameLength = frames
            let samples = try #require(pcm.floatChannelData?[0])
            for i in 0..<Int(frames) { samples[i] = i < 6 * rate ? 0 : sin(Float(i) * 0.1) * 0.1 }
            let url = vault.audio(.microphone, for: note.id)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: pcm)
            let raw = try TurnAudio(url).read(6.5..<9.5, filling: true)
            #expect(abs(raw.count - 48000) <= 320, "rate=\(rate) count=\(raw.count)")
            #expect(raw.contains { $0 != 0 }, "rate=\(rate)")
            let data = try await VoiceAuditSession.audio(clip, source: tail, vault: vault, enhanced: false)
            #expect(abs(data.count - (44 + 3 * 32000)) < 640)
            #expect(data.dropFirst(44).contains { $0 != 0 })
        }
    }
}
