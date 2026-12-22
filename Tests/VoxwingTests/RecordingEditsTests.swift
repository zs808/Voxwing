import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite struct RecordingEditsTests {
    private func fixture(_ body: (Workspace, NotebookVault, Meeting, Meeting) async throws -> Void) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: root, key: SymmetricKey(size: .bits256))
        let app = Workspace(demo: false)
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        defer {
            app.player.close()
            app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        func make(_ name: String, _ start: Double, _ value: Int16) throws -> Meeting {
            var note = Meeting(title: name, origin: .room, startedAt: .now.addingTimeInterval(start))
            note.duration = 2
            note.tracks = [.microphone]
            if start < -5 {
                note.state = .interrupted
                let id = note.addSpeaker(name: "Named")
                note.utterances = [Utterance(speaker: id, start: 0, end: 1, text: "Reviewed", track: .microphone, edited: true)]
                note.recap.overview = "Reviewed summary"
                note.notes = "Personal"
            }
            #expect(app.insert(note))
            let file = try AudioFiles.writableFile(vault.audio(.microphone, for: note.id))
            let block = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_000))
            block.frameLength = 32_000
            try #require(block.int16ChannelData?[0]).update(repeating: value, count: 32_000)
            try file.write(from: block)
            file.close()
            return note
        }
        let a = try make("A", -6, 0)
        let b = try make("B", -3, 400)
        try await body(app, vault, a, b)
    }

    @Test func retentionUndoAndRestartKeepEverySource() async throws {
        try await fixture { app, vault, a, b in
            let files = [vault.document(a.id), vault.document(b.id), vault.audio(.microphone, for: a.id),
                         vault.audio(.microphone, for: b.id)]
            let before = try files.map { try Data(contentsOf: $0) }
            let joined = try RecordingEdit.join([a, b], title: "Merged", fill: false)
            try app.saveRecordingEdit([joined], from: [a, b])
            #expect(app.visible.map(\.id) == [joined.id])
            let parts = try RecordingEdit.split(joined, at: 2, first: "One", second: "Two")
            try app.saveRecordingEdit(parts, from: [joined])
            app.meetings = try vault.load().meetings
            #expect(Set(app.visible.map(\.id)) == Set(parts.map(\.id)))
            #expect(app.meeting(parts[0].id)?.tracks == [.microphone])
            #expect(app.meeting(parts[0].id)?.speakers.first?.name == "Named")
            app.preferences.lifetime = .onTranscript
            app.applyRetention()
            #expect(throws: RecordingEdit.Failure.self) { try app.eraseAudio(a.id) }
            app.destroy(.note(b.id))
            #expect(app.meeting(b.id) != nil)
            app.undoRecordingEdit(parts[1])
            #expect(app.visible.map(\.id) == [joined.id])
            app.undoRecordingEdit(joined)
            app.meetings = try vault.load().meetings
            #expect(Set(app.visible.map(\.id)) == [a.id, b.id])
            #expect(try files.map { try Data(contentsOf: $0) } == before)
            #expect(app.meeting(a.id)?.recap == a.recap)
        }
    }

    @Test func slicedAudioAndSilenceHaveExactSampleBoundaries() async throws {
        try await fixture { app, vault, a, b in
            var other = b
            other.startedAt = a.startedAt.addingTimeInterval(3)
            let joined = try RecordingEdit.join([a, other], title: "Joined", fill: true)
            let tail = try RecordingEdit.split(joined, at: 1.5, first: "One", second: "Two")[1]
            let rendered = try await AudioFiles.resolved(tail, track: .microphone, vault: vault)
            defer { rendered.cleanUp() }
            let input = try AVAudioFile(forReading: rendered.url, commonFormat: .pcmFormatInt16, interleaved: false)
            #expect(input.length == 56_000)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 56_000))
            var samples: [Int16] = []
            while input.framePosition < input.length {
                try input.read(into: buffer)
                try #require(buffer.frameLength > 0)
                let ptr = try #require(buffer.int16ChannelData?[0])
                samples += UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength))
            }
            try #require(samples.count == 56_000)
            #expect(samples[23_999] == 0 && samples[24_000] == 400 && samples[55_999] == 400)
            let url = vault.root.appending(path: "edited.wav")
            try await AudioFiles.exportRecording(tail, vault: vault, to: url)
            #expect(try AudioFiles.duration(url) == 3.5)
            try app.player.load(tail, from: vault)
            #expect(app.player.duration == 3.5)
            app.player.seek(2)
            #expect(app.player.time == 2)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local"))
    func playEditedSilenceAndStopOnLock() async throws {
        try await fixture { app, vault, a, b in
            let joined = try RecordingEdit.join([a, b], title: "Joined", fill: false)
            try app.player.load(joined, from: vault)
            app.player.play(from: 0.2, for: 1.5)
            #expect(app.player.playing)
            let deadline = ContinuousClock.now + .seconds(4)
            while app.player.time <= 0.2 && app.player.playing && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(app.player.time > 0.2 && app.player.time <= 1.7)
            app.prepareForSleep()
            #expect(!app.player.playing)
        }
    }

    @Test func previewAndExecutionAgreeEvenWhenOnlyTheSecondRecordingNeedsCloudAudio() throws {
        var a = Meeting(title: "A", origin: .imported)
        a.duration = 100
        a.tracks = [.imported]
        var b = Meeting(title: "B", origin: .imported, startedAt: a.startedAt.addingTimeInterval(120))
        b.duration = 100
        b.tracks = [.imported]
        let speaker = a.addSpeaker(name: "Named")
        a.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Test", track: .imported)]
        var preferences = Preferences()
        preferences.workflow.imported.engine = .openAI
        preferences.workflow.imported.summarize = false
        preferences.workflow.imported.merge = .off
        for local in [false, true] {
            b.localOnly = local
            let joined = try RecordingEdit.join([a, b], title: "Joined", fill: false)
            let job = RecordingWorkflow(joined, settings: preferences)
            #expect(job.provider == (local ? .device : .openAI))
            #expect(job == RecordingWorkflow.mergePreview([a, b], settings: preferences))
        }
    }

    @Test func resumeTwiceIncludesAllRecordings() async throws {
        try await fixture { app, vault, a, b in
            app.change(b.id) { $0.continuationOf = a.id; $0.state = .interrupted }
            var c = Meeting(title: "Third", origin: .room)
            c.continuationOf = b.id
            c.duration = 2
            c.tracks = [.microphone]
            #expect(app.insert(c))
            try FileManager.default.copyItem(at: vault.audio(.microphone, for: a.id), to: vault.audio(.microphone, for: c.id))
            var settings = Preferences()
            settings.workflow.after.transcribe = .off
            settings.workflow.after.summarize = false
            let live = LiveSession(id: c.id, app: nil, microphone: true, room: true, settings: settings)
            try await app.finishContinuation(live, parent: b.id)
            let joined = try #require(app.visible.first)
            await app.jobs[joined.id]?.value
            #expect(joined.recordingEdit?.parents == [a.id, b.id, c.id])
            #expect(joined.duration == 6)
            #expect(joined.speakers.first?.name == "Named")
            #expect(app.session == nil)
        }
    }

    @Test func joinedRecordingAlignsAfterLastMissingPieceAndCanRetryWithoutTranscribing() async throws {
        try await fixture { app, vault, original, b in
            app.preferences.workflow.after.engine = .codex
            app.preferences.workflow.after.merge = .astra
            app.preferences.workflow.after.summarize = false
            app.preferences.workflow.splitMode = .off
            app.change(original.id) { a in
                let id = a.addSpeaker()
                a.speakers[1].suggestedName = "Provisional"
                a.speakers[1].voiceSuggestion = true
                // Keep this anonymous turn eligible for the cross-clip comparison.
                a.utterances[0].end = 0.5
                a.utterances.append(Utterance(speaker: id, start: 0.5, end: 2, text: "First", track: .microphone, modelClip: 0))
            }
            let a = try #require(app.meeting(original.id))
            let joined = try RecordingEdit.join([a, b], title: "Joined", fill: false)
            try app.saveRecordingEdit([joined], from: [a, b])
            let calls = Mutex<[String]>([])
            let fake = NotebookIntelligence(config: .init(provider: .codex, model: "fake")) { rules, input, file in
                let url = try #require(file)
                if rules.contains("Compare speakers") {
                    calls.withLock { $0.append("compare") }
                    #expect(!(rules + input).contains("Provisional"))
                    #expect(try AudioFiles.duration(url) == 8)
                    return #"{"labels":{"1":"B","2":"B"},"lowConfidence":[]}"#
                }
                calls.withLock { $0.append("transcribe") }
                #expect(try AudioFiles.duration(url) == 2)
                return #"{"segments":[{"speaker":"A","start":0,"end":1.6,"text":"Second"}]}"#
            }
            let job = RecordingWorkflow(joined, settings: app.preferences)
            try await app.processRecording(joined, job: job, engine: fake)
            var saved = try #require(app.meeting(joined.id))
            #expect(calls.withLock { $0 } == ["transcribe", "compare"])
            #expect(saved.speakers.count == 2 && saved.speakers.first?.name == "Named")
            #expect(saved.speakers.last?.suggestedName == "Provisional")
            #expect(saved.utterances.map(\.text) == ["Reviewed", "First", "Second"])
            #expect(saved.utterances.map(\.modelClip) == [nil, 0, 1])
            #expect(saved.utterances.map(\.speaker) == ["p1", "p2", "p2"])
            saved.restoreTranscript()
            #expect(saved.speakers.count == 3 && !saved.needsRecordingText)
            app.change(joined.id) { note in
                note.restoreTranscript()
                // Simulate a meeting saved before clip IDs were retained.
                for i in note.utterances.indices { note.utterances[i].modelClip = nil }
            }
            let legacy = try #require(app.meeting(joined.id))
            var oldCopy = legacy
            oldCopy.recordingEdit?.pieces[0].origin = nil
            #expect(app.comparisonSource(oldCopy).recordingEdit?.pieces[0].origin == a.origin)
            #expect(oldCopy.recordingEdit?.pieces[0].origin == nil)
            let retry = RecordingWorkflow(legacy, settings: app.preferences)
            #expect(!retry.transcribe && !retry.summarize && retry.provider == .codex)
            #expect(retry.comparisonOnly)
            // A recap-only engine is not a grant for voice comparison on resume.
            try await app.processEditedRecording(legacy, job: retry, recapEngine: fake)
            #expect(app.meeting(joined.id) == legacy)
            try await app.processRecording(legacy, job: retry, engine: fake)
            #expect(calls.withLock { $0 } == ["transcribe", "compare", "compare"])
            let restored = try #require(try vault.load().meetings.first { $0.id == joined.id })
            #expect(restored.speakers.count == 2 && restored.utterances.map(\.id) == legacy.utterances.map(\.id))
            #expect(app.meeting(a.id) == a && app.meeting(b.id) == b)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local"))
    func autoAlignsJoinedSpeechWithInstalledLocalModel() async throws {
        try await fixture { app, vault, _, _ in
            try #require(await app.voices.isInstalled(.speakers))
            app.installed.insert(.speakers)
            app.preferences.speakerSeparation = false
            app.preferences.workflow.after.merge = .automatic
            app.preferences.workflow.after.summarize = false
            app.preferences.workflow.splitMode = .off
            let script = [
                ("Tingting", "今天我们先确认下周的会议时间，然后再聊一下本月的计划。请大家看一下日历，周五上午是否方便。"),
                ("Thomas", "Bonjour à toute l'équipe. Je propose de commencer vendredi matin à neuf heures. Nous avons beaucoup de travail cette semaine."),
                ("Tingting", "这个时间我这边没有问题。我会在会议结束以后，把更新过的日程表发给大家，谢谢大家的配合。"),
                ("Thomas", "Merci beaucoup pour cette réunion. Nous avons bien avancé et je vais préparer le compte rendu avant vendredi.")
            ]
            var parts: [Meeting] = []
            for (i, line) in script.enumerated() {
                var part = Meeting(title: "Audio", origin: .room, startedAt: Date(timeIntervalSince1970: Double(i * 60)))
                part.tracks = [.microphone]
                let url = vault.audio(.microphone, for: part.id)
                try NotebookVault.makePrivate(url.deletingLastPathComponent())
                let status = try await Task.detached {
                    let say = Process()
                    say.executableURL = URL(filePath: "/usr/bin/say")
                    say.arguments = ["-v", line.0, "-o", url.path, "--file-format=caff", "--data-format=LEI16@16000", line.1]
                    try say.run()
                    say.waitUntilExit()
                    return say.terminationStatus
                }.value
                try #require(status == 0)
                part.duration = try AudioFiles.duration(url)
                let speaker = part.addSpeaker()
                part.speakers[0].suggestedName = "Same suggestion"
                part.speakers[0].voiceSuggestion = true
                part.utterances = [Utterance(speaker: speaker, start: 0, end: part.duration, text: line.1,
                                             track: .microphone, modelClip: 0)]
                try #require(app.insert(part))
                parts.append(part)
            }
            let joined = try RecordingEdit.join(parts, title: "Synthetic", fill: false)
            try app.saveRecordingEdit([joined], from: parts)
            let job = RecordingWorkflow(joined, settings: app.preferences)
            try #require(job.provider == .device && !job.transcribe)
            try await app.processRecording(joined, job: job)
            let saved = try #require(app.meeting(joined.id))
            #expect(saved.utterances.map(\.speaker) == ["p1", "p2", "p1", "p2"])
            #expect(saved.speakers.count == 2 && saved.speakerChanges?.before == 4)
            #expect(saved.utterances.map(\.text) == joined.utterances.map(\.text))

            // Enroll from one source, then identify the same voice speaking
            // different words in a held-out source. The other guest is unknown.
            let transcriber = FileTranscriber(voices: app.voices)
            let excerpts = EnrollmentClip.candidates(in: parts[0])["p1"] ?? []
            let enrollment = try await transcriber.samples(for: parts[0], vault: vault, excerpts: excerpts)
            let contact = KnownVoice(name: "Enrolled", vector: try #require(enrollment.first?.vector))
            var heldOut = try RecordingEdit.join(Array(parts.suffix(2)), title: "Held out", fill: false)
            for i in heldOut.speakers.indices { heldOut.rename(heldOut.speakers[i].id, to: "") }
            let match = try await transcriber.rematch(heldOut, vault: vault, contacts: [contact])
            #expect(match.count == 1)
            #expect(match.speakers[0].suggestedName == contact.name && match.speakers[1].suggestedName == nil)

            // Only an explicit confirmation may teach the local directory.
            app.preferences.matchVoices = true
            app.knownVoices = [contact]
            heldOut.speakers = match.speakers
            try #require(app.insert(heldOut))
            try #require(app.canLearnVoice(in: heldOut))
            try app.confirmSpeaker(heldOut.speakers[0], in: heldOut, name: contact.name, learn: contact)
            await app.jobs[heldOut.id]?.value
            let learned = try #require(app.knownVoices.first)
            #expect(learned.corrections?.count == 1)
            #expect(learned.samples == contact.samples)
            #expect(learned.referenceMP3 == nil)
            #expect(try vault.loadVoices() == [learned])
            let edited = try #require(app.meeting(heldOut.id))
            #expect(edited.speakers[0].name == contact.name)
            #expect(edited.utterances == heldOut.utterances)
            try app.confirmSpeaker(edited.speakers[0], in: edited, name: "Guest", learn: nil)
            #expect(try vault.loadVoices() == [contact])
            #expect(app.knownVoices == [contact])
            #expect(app.meeting(parts[2].id) == parts[2])
        }
    }

    @Test func compareOnlyPreviewHonorsVoiceHintsAndProcessingScope() throws {
        func make(_ n: Int) -> Meeting {
            var note = Meeting(title: "Part", origin: .room, startedAt: Date(timeIntervalSince1970: Double(n * 30)))
            note.tracks = [.microphone]
            note.duration = 20
            let id = note.addSpeaker()
            note.speakers[0].suggestedName = "Maybe"
            note.speakers[0].voiceSuggestion = true
            note.utterances = [Utterance(speaker: id, start: 0, end: 4, text: "Test", track: .microphone, modelClip: 0)]
            return note
        }
        var options = Preferences()
        options.workflow.after.engine = .openAI
        options.workflow.after.summarize = false
        for method in WorkflowMerge.allCases {
            options.workflow.after.merge = method
            for local in [true, false] {
                var second = make(1)
                second.localOnly = local
                let parts = [make(0), second]
                let joined = try RecordingEdit.join(parts, title: "Joined", fill: false)
                let job = RecordingWorkflow(joined, settings: options)
                #expect(job == RecordingWorkflow.mergePreview(parts, settings: options))
                #expect(job.provider == (local || method != .astra ? .device : .openAI))
                #expect(!job.transcribe && !job.summarize)
                #expect(job.flow.clusterLocally(joined.speakers, installed: true, separate: false) ==
                        (method == .automatic || method == .local))
                #expect(!job.flow.clusterLocally(joined.speakers, installed: false, separate: true))
                if method == .local || method == .automatic {
                    #expect(job.missedLocalMerge(for: joined, installed: false))
                    #expect(!job.missedLocalMerge(for: joined, installed: true))
                }
                #expect(joined.utterances.map(\.modelClip) == [0, 1])
            }
        }
    }

    @Test func fillsOnlyUntranscribedPiecesOnce() async throws {
        try await fixture { app, _, a, b in
            app.preferences.workflow.after.engine = .codex
            app.preferences.workflow.after.summarize = false
            app.preferences.workflow.after.transcribe = .always
            let result = try RecordingEdit.join([a, b], title: "Joined", fill: false)
            try app.saveRecordingEdit([result], from: [a, b])
            let calls = Mutex(0)
            let fake = NotebookIntelligence(config: .init(provider: .codex, model: "fake")) { _, _, file in
                calls.withLock { $0 += 1 }
                let url = try #require(file)
                #expect(try AudioFiles.duration(url) == 2)
                return #"{"segments":[{"speaker":"A","start":0,"end":1,"text":"New audio"}]}"#
            }
            try await app.processRecording(result, job: RecordingWorkflow(result, settings: app.preferences), engine: fake)
            let saved = try #require(app.meeting(result.id))
            #expect(calls.withLock { $0 } == 1)
            #expect(saved.utterances.first?.edited == true && saved.speakers.first?.name == "Named")
            #expect(saved.utterances.map(\.text) == ["Reviewed", "New audio"])
            #expect(saved.utterances.last?.start == 2)
            #expect(!RecordingWorkflow(saved, settings: app.preferences).transcribe)
        }
    }

    @Test func modelUsesOnlyTextAndUncertainEndingsStaySuggestions() async throws {
        try await fixture { app, _, original, _ in
            var note = original
            note.duration = 120
            note.state = .ready
            for i in 1...7 {
                note.utterances.append(Utterance(speaker: "p1", start: Double(i * 15), end: Double(i * 15 + 10),
                                                  text: "line \(i)", track: .microphone))
            }
            app.change(note.id) { $0 = note }
            func model(_ distinct: Bool) -> NotebookIntelligence {
                NotebookIntelligence(config: .init(provider: .codex, model: "test")) { _, text, url in
                    #expect(url == nil && !text.contains("Named") && !text.contains("Personal"))
                    return #"{"line":5,"first":"Main","second":"Follow up","reason":"adjourned","closing":4,"distinct":\#(distinct)}"#
                }
            }
            #expect(app.preferences.workflow.splitMode == .suggest)
            let status0 = try await app.checkBoundary(note.id, settings: app.preferences, engine: model(true))
            #expect(!status0)
            #expect(app.meeting(note.id)?.splitSuggestion?.line == note.utterances[4].id)
            app.preferences.workflow.splitMode = .automatic
            app.preferences.workflow.after.summarize = false
            let status1 = try await app.checkBoundary(note.id, settings: app.preferences, engine: model(false))
            #expect(!status1)
            let didSplit = try await app.checkBoundary(note.id, settings: app.preferences, engine: model(true))
            #expect(didSplit)
            #expect(app.meetings.filter { $0.recordingEdit != nil }.count == 2)
            #expect(app.meeting(original.id)?.recap == original.recap)
            note.localOnly = true
            await #expect(throws: IntelligenceFailure.privacy) { try await model(true).recordingBoundary(note) }
        }
    }
}
