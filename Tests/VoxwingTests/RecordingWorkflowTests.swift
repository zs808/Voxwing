import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchAudio
@testable import FinchEngine
@testable import FinchIntelligence
@testable import Voxwing

@MainActor @Suite
struct RecordingWorkflowTests {
    private let bundle = "com.example.meeting"

    private func settings() -> Preferences {
        var p = Preferences()
        p.finishedSetup = true
        p.autoStart = true
        p.automaticApps = [bundle]
        p.workflow.shared.engine = .codex
        p.workflow.shared.summarize = true
        p.workflow.shared.inspect = false
        p.workflow.shared.enhance = .off
        p.workflow.shared.compress = .off
        return p
    }

    private func fixture(_ test: (Workspace, Meeting, LiveSession) async throws -> Void) async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        app.sessionGate = SessionGate(consoleReady: { true })
        let vault = try NotebookVault(directory: folder, key: SymmetricKey(size: .bits256))
        app.vault = vault
        defer { app.shutdown(); try? FileManager.default.removeItem(at: folder) }
        app.preferences = settings()
        app.preferences.automaticCloudEnabled = true
        var note = Meeting(title: "Private title", origin: .call)
        note.tracks = [.system]
        note.duration = 2
        note.notes = "Private notes"
        try #require(app.insert(note))
        let file = try AudioFiles.writableFile(vault.audio(.system, for: note.id))
        let block = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_000))
        block.frameLength = 32_000
        try #require(block.int16ChannelData?[0]).update(repeating: 12, count: 32_000)
        try file.write(from: block)
        file.close()
        let live = LiveSession(id: note.id, app: nil, microphone: true, room: false,
                               settings: app.preferences.forWorkflow(app.preferences.workflow.after))
        live.automaticAppID = bundle
        try await test(app, note, live)
    }

    private final class Calls: Sendable {
        let values = Mutex<[String]>([])
    }

    private func engine(_ calls: Calls, failSummary: Bool = false) -> NotebookIntelligence {
        NotebookIntelligence(config: .init(provider: .codex, model: "test")) { _, input, url in
            #expect(!input.contains("Private notes") && !input.contains("Private title"))
            if url != nil {
                calls.values.withLock { $0.append("audio") }
                return #"{"segments":[{"speaker":"A","start":0,"end":0.95,"text":"The new transcript."}]}"#
            }
            calls.values.withLock { $0.append("summary") }
            if failSummary { throw IntelligenceFailure.noContent }
            return #"{"overview":"Decision recorded.","items":[]}"#
        }
    }

    @Test func copiedOpenAIDiagnosticsPreserveIdentifiersAndDisplayOnlyRedactedFields() throws {
        let records = Mutex<[ModelRequest]>([])
        let identifier = "req_" + String(repeating: "e14798ab", count: 10)
        ModelRequest.$observe.withValue({ row in records.withLock { $0.append(row) } }) {
            let probe = RequestProbe(provider: .openAI, audio: true)
            probe.response(200, requestID: identifier)
            probe.openAIError(["code": "unknown_stream_error", "message": "Try later. Bearer sample_value",
                               "request_id": "req_body", "id": "resp_private", "input": "transcript_private"])
            probe.finish(ModelError.invalidResponse)
        }
        let rows = records.withLock { $0 }
        let failure = try #require(rows.last)
        let text = failure.diagnosticText
        #expect(rows.first?.diagnostics.isEmpty == true)
        #expect(rows[1].diagnostics.map(\.value) == [identifier])
        #expect(failure.diagnostics.map(\.value) == ["unknown_stream_error", "Try later. [redacted]", identifier])
        #expect(text.contains("HTTP 200") && text.contains(identifier) && text.contains("unknown_stream_error"))
        #expect(!text.contains("sample_value") && !text.contains("private") && !text.contains("req_body"))
    }

    @Test func failedRetranscriptionKeepsOriginalAudioAndRequestDetails() async throws {
        try await fixture { app, note, _ in
            let vault = try #require(app.vault)
            app.change(note.id) {
                let speaker = $0.addSpeaker()
                $0.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Keep this", track: .system)]
                $0.transcriptComplete = true
                $0.recap = Recap(overview: "Prior summary")
            }
            let original = try #require(app.meeting(note.id))
            let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "test")) { _, _, _ in
                let probe = RequestProbe(provider: .openAI, audio: true)
                probe.response(200)
                probe.reasoning()
                probe.usage(["input_tokens": 20, "output_tokens": 10, "output_tokens_details": ["reasoning_tokens": 6]])
                probe.finish()
                return "Malformed response"
            }
            app.run(note.id, "Test transcription") {
                _ = try await engine.transcribe(original, vault: vault)
            }
            let job = try #require(app.jobs[note.id])
            await job.value
            let progress = try #require(try await PendingTranscription.load(note.id, vault: vault))
            #expect(progress.completed == 0 && progress.total == 1)
            #expect(app.meeting(note.id) == original)
            let log = try await RequestJournal.load(note.id, vault: vault)
            #expect(log.count == 1 && log.first?.error != nil && log.first?.reasoningStarted != nil)
            #expect(log.first?.total == 30 && log.first?.reasoning == 6 && log.first?.firstText == nil)
            app.preferences.lifetime = .onTranscript
            app.applyRetention()
            #expect(app.meeting(note.id)?.tracks == [.system])
            #expect(FileManager.default.fileExists(atPath: vault.audio(.system, for: note.id).path))
            try PendingTranscription.discard(note.id, vault: vault)
            #expect(!vault.hasPendingTranscript(note.id))
            #expect(app.meeting(note.id) == original)
        }
    }

    @Test func cloudIdentificationWaitsForApprovalAndRejectsChangedSettings() async throws {
        try await fixture { app, note, _ in
            app.installed = [.speakers, .turnReview]
            app.preferences.matchVoices = false
            app.startRecognition(note)
            guard case .confirmRecognition(let request) = app.sheet else {
                Issue.record("Expected confirmation before sending audio")
                return
            }
            #expect(request.job.provider == .codex && !request.job.summarize)
            #expect(app.jobs[note.id] == nil)
            app.confirmRecognition(UUID())
            #expect(app.sheet != nil && app.jobs[note.id] == nil)
            app.preferences.workflow.shared.engine = .openAI
            app.confirmRecognition(request.id)
            #expect(app.sheet == nil && app.jobs[note.id] == nil)
        }
    }

    @Test func countdownReusesLocalCaptionsWithSharedCloudProvider() async throws {
        try await fixture { app, note, live in
            #expect(live.usesLocalCaptions)
            #expect(live.settings.automaticEngine == .codex)
            app.preferences.workflow.shared.summarize = false
            app.change(note.id) { record in
                let speaker = record.addSpeaker()
                record.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Local", track: .system)]
            }
            let calls = Calls()
            try await app.finishCapture(live, workflowEngine: engine(calls))
            #expect(calls.values.withLock { $0 }.isEmpty)
        }
    }

    @Test func automaticRecordingAloneDoesNotAuthorizeDelivery() throws {
        var p = settings()
        let saved = try JSONEncoder().encode(p)
        #expect(!String(decoding: saved, as: UTF8.self).contains("automaticCallWorkflow"))
        let previous = try JSONDecoder().decode(Preferences.self, from: saved)
        #expect(!previous.automaticCloudEnabled)
        p.automaticCloudEnabled = true
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(p))
        #expect(restored.permitsAutomaticWorkflow(for: bundle, startedWith: p))
        #expect(!restored.permitsAutomaticWorkflow(for: bundle, startedWith: previous))
        #expect(!restored.permitsAutomaticWorkflow(for: "another.app", startedWith: p))
        p.automaticCloudEnabled = false
        p.automaticCloudEnabled = true
        #expect(!restored.permitsAutomaticWorkflow(for: bundle, startedWith: p))
        p.workflow.shared.transcribe = .off
        #expect(!p.automaticCloudEnabled)
    }

    @Test func upgradeRequiresFreshOptInWithoutLosingOtherWorkflowChoices() async throws {
        try await fixture { app, _, _ in
            let vault = try #require(app.vault)
            var legacy = settings()
            legacy.workflow.summarizeDiscussion = true
            let encoded = try JSONEncoder().encode(legacy)
            var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            object.removeValue(forKey: "manualRecapDefaults")
            let old = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object))
            try vault.saveSettings(old)
            var upgraded = try Preferences.read(from: vault)
            #expect(!upgraded.workflow.after.summarize && !upgraded.workflow.imported.summarize)
            #expect(!upgraded.workflow.summarizeDiscussion)
            #expect(upgraded.workflow.after.engine == .codex && upgraded.workflow.imported.engine == .codex)
            upgraded.workflow.shared.summarize = true
            try upgraded.save(to: vault)
            let restored = try Preferences.read(from: vault)
            #expect(restored.workflow.after.summarize && restored.workflow.imported.summarize)
        }
    }

    @Test(arguments: [MeetingOrigin.room, .call, .imported])
    func workflowWaitsForSpeakerReviewBeforeManualRecap(origin: MeetingOrigin) async throws {
        try await fixture { app, note, _ in
            var source = note
            source.origin = origin
            app.change(note.id) { $0 = source }
            app.preferences.workflow.shared.summarize = Preferences().workflow.after.summarize
            let job = RecordingWorkflow(source, settings: app.preferences)
            #expect(job.transcribe && !job.summarize)
            let calls = Calls()
            try await app.processRecording(source, job: job, engine: engine(calls))
            let draft = try #require(app.meeting(note.id))
            #expect(draft.recap.isEmpty && draft.title == source.title)
            #expect(calls.values.withLock { $0 } == ["audio"])
            let who = try #require(draft.speakers.first?.id)
            app.change(note.id) { $0.rename(who, to: "Lee") }
            let reviewed = try #require(app.meeting(note.id))
            let choice = AnalysisChoice(job.settings, for: reviewed)
            try await app.generateRecap(note.id, choice: choice, preferences: job.settings, engine: engine(calls))
            #expect(calls.values.withLock { $0 } == ["audio", "summary"])
            let saved = try #require(app.meeting(note.id))
            #expect(saved.speaker(who)?.name == "Lee" && !saved.recap.isEmpty)
            try await app.processRecording(saved, job: RecordingWorkflow(saved, settings: app.preferences), engine: engine(calls))
            #expect(app.meeting(note.id)?.recap == saved.recap)
            #expect(calls.values.withLock { $0 } == ["audio", "summary"])
        }
    }

    @Test func disablingRecapAfterStartStillKeepsTranscription() async throws {
        try await fixture { app, note, _ in
            let job = RecordingWorkflow(note, settings: app.preferences)
            #expect(job.summarize)
            app.preferences.workflow.shared.summarize = false
            let calls = Calls()
            try await app.processRecording(note, job: job, engine: engine(calls))
            #expect(calls.values.withLock { $0 } == ["audio"])
            #expect(app.meeting(note.id)?.recap.isEmpty == true)
        }
    }

    @Test func normalCountdownEndTranscribesOnceAndSummarizes() async throws {
        try await fixture { app, note, live in
            let calls = Calls()
            #expect(app.canProcessAutomaticCall(live, app: bundle))
            try await app.finishCapture(live, workflowEngine: engine(calls))
            let result = try #require(app.meeting(note.id))
            #expect(calls.values.withLock { $0 } == ["audio", "summary"])
            #expect(result.utterances.first?.text == "The new transcript.")
            #expect(result.recap.overview == "Decision recorded.")
            #expect(result.transcriptComplete == true)
            #expect(app.automaticWorkflowJobs.isEmpty)
        }
    }

    @Test func automaticReuseSkipsAudioEvenWhenCompressionFailed() async throws {
        try await fixture { app, note, live in
            app.change(note.id) { record in
                let speaker = record.addSpeaker()
                record.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Live", track: .system)]
                record.warn("Compression failed")
            }
            let calls = Calls()
            try await app.finishCapture(live, workflowEngine: engine(calls))
            #expect(calls.values.withLock { $0 } == ["summary"])
            #expect(app.meeting(note.id)?.utterances.first?.text == "Live")
        }
    }

    @Test func hiddenOptionsAreInactiveOnSavedRecordings() {
        var note = Meeting(title: "Import", origin: .imported)
        for offset in 0...1 {
            let speaker = note.addSpeaker()
            note.utterances.append(Utterance(speaker: speaker, start: Double(offset), end: Double(offset+1),
                                             text: "Example", track: .imported))
        }
        var p = settings()
        p.matchVoices = true
        #expect(RecordingWorkflow(note, settings: p).settings.matchVoices)
        p.workflow.shared.transcribe = .off
        p.workflow.shared.summarize = false
        let job = RecordingWorkflow(note, settings: p)
        #expect(job.provider == .device && !job.flow.canMatch && !job.settings.matchVoices)
        #expect(!job.transcribe && !job.summarize)
        p.workflow.shared.engine = .openAI
        p.workflow.shared.transcribe = .automatic
        p.workflow.shared.summarize = true
        p.liveCaptions = true
        note.origin = .call
        #expect(RecordingWorkflow(note, settings: p).provider == .openAI)
        #expect(p.automaticEngine == .openAI)
    }

    @Test func failedRevocationIsRetriedBeforeExit() async throws {
        try await fixture { app, _, _ in
            let vault = try #require(app.vault)
            let file = vault.root.appending(path: "Settings.v1")
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            app.hasBooted = true
            app.preferences.automaticCloudEnabled = false
            #expect(app.settingsPending && !app.preferences.autoStart)
            #expect(!app.flushPendingChanges())
            try FileManager.default.removeItem(at: file)
            #expect(app.flushPendingChanges())
            let recovered = try Preferences.read(from: vault)
            #expect(!recovered.automaticCloudEnabled && !recovered.autoStart)
        }
    }

    @Test func failedTranscriptSaveStopsSecondaryRequests() async throws {
        try await fixture { app, note, live in
            let vault = try #require(app.vault)
            let file = vault.document(note.id)
            try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("original"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            let calls = Calls()
            do {
                try await app.finishCapture(live, workflowEngine: engine(calls))
                Issue.record("Expected failed write")
            } catch Workspace.WorkflowError.unsaved {}
            #expect(calls.values.withLock { $0 } == ["audio"])
            #expect(app.dirty.contains(note.id))
            try FileManager.default.removeItem(at: file)
            #expect(app.flushPendingChanges())
            #expect(try vault.load().meetings.first?.utterances.first?.text == "The new transcript.")
        }
    }

    @Test func revokingCloudDuringTranscriptionCancelsTheRecap() async throws {
        try await fixture { app, note, live in
            let stream = AsyncStream<Void>.makeStream()
            let calls = Calls()
            let fake = NotebookIntelligence(config: .init(provider: .codex, model: "test")) { _, _, _ in
                calls.values.withLock { $0.append("request") }
                stream.continuation.yield()
                try await Task.sleep(for: .seconds(3))
                return #"{"segments":[{"speaker":"A","start":0,"end":0.95,"text":"Late text"}]}"#
            }
            app.run(note.id, "Test") {
                defer { stream.continuation.finish() }
                try await app.finishCapture(live, workflowEngine: fake)
            }
            for await _ in stream.stream {
                app.preferences.automaticCloudEnabled = false
                break
            }
            await app.jobs[note.id]?.value
            #expect(calls.values.withLock { $0 } == ["request"])
            #expect(app.automaticWorkflowJobs.isEmpty && app.meeting(note.id) == note)
        }
    }

    @Test func revocationIsImmediateAndDoesNotReviveAnEarlierCall() async throws {
        try await fixture { app, note, live in
            live.automaticAppID = nil
            live.followsCall = true
            #expect(!app.canProcessAutomaticCall(live, app: bundle))
            live.automaticAppID = bundle
            app.change(note.id) { $0.state = .interrupted }
            #expect(!app.canProcessAutomaticCall(live, app: bundle))
            app.change(note.id) { $0.state = .ready }
            app.session = live
            app.setPrivacy(note.id, local: true, share: false)
            app.setPrivacy(note.id, local: false, share: false)
            app.session = nil
            #expect(live.automaticProcessingCancelled)
            #expect(!app.canProcessAutomaticCall(live, app: bundle))
            let saved = app.preferences
            app.preferences.workflow.shared.engine = .openAI
            #expect(app.preferences.automaticCallWorkflow == nil)
            app.preferences = saved
            app.preferences.automaticApps.insert("new.app")
            #expect(app.preferences.automaticCallWorkflow == nil)
            app.preferences = saved
            app.preferences.ignoreApps = bundle
            #expect(app.preferences.automaticCallWorkflow == nil)
            app.preferences = saved
            app.preferences.autoStart = false
            app.preferences.autoStart = true
            #expect(app.preferences.automaticCallWorkflow == nil)
        }
    }

    @Test func manualRerunUsesTheRightStageAndPreservesEditedText() async throws {
        try await fixture { app, note, _ in
            var edited = note
            let speaker = edited.addSpeaker()
            edited.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Keep this", track: .system)]
            edited.utterances[0].edited = true
            edited.recap = Recap(overview: "Prior summary")
            app.change(note.id) { $0 = edited }
            let job = RecordingWorkflow(edited, settings: app.preferences)
            #expect(job.provider == .codex && !job.transcribe && !job.replace)
            let calls = Calls()
            try await app.processRecording(edited, job: job, engine: engine(calls))
            #expect(calls.values.withLock { $0 } == ["summary"])
            var result = try #require(app.meeting(note.id))
            #expect(result.utterances == edited.utterances)
            result.restoreRecap()
            #expect(result.recap == edited.recap)
            edited.origin = .imported
            #expect(RecordingWorkflow(edited, settings: app.preferences).provider == .codex)
            edited.localOnly = true
            #expect(RecordingWorkflow(edited, settings: app.preferences).provider == .device)
        }
    }

    @Test func fullPassRetainsTheOldVersionEvenIfRecapFails() async throws {
        try await fixture { app, note, _ in
            app.preferences.workflow.shared.transcribe = .always
            var old = note
            let speaker = old.addSpeaker()
            old.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Prior text", track: .system)]
            old.recap = Recap(overview: "Prior summary")
            app.change(note.id) { $0 = old }
            let job = RecordingWorkflow(old, settings: app.preferences)
            #expect(job.transcribe && job.replace)
            let calls = Calls()
            do {
                try await app.processRecording(old, job: job, engine: engine(calls, failSummary: true))
                Issue.record("Expected a recap failure")
            } catch {}
            #expect(calls.values.withLock { $0 } == ["audio", "summary"])
            var result = try #require(app.meeting(note.id))
            #expect(result.utterances.first?.text == "The new transcript.")
            result.restoreTranscript()
            #expect(result.utterances == old.utterances && result.recap == old.recap)
        }
    }

    @Test func buttonRunsLocalStepsAndIgnoresASecondPress() async throws {
        try await fixture { app, note, _ in
            app.preferences.workflow.shared.engine = .device
            app.preferences.workflow.shared.transcribe = .off
            var existing = note
            let speaker = existing.addSpeaker()
            existing.utterances = [Utterance(speaker: speaker, start: 0, end: 1, text: "Keep this", track: .system)]
            app.change(note.id) { $0 = existing }
            let job = RecordingWorkflow(existing, settings: app.preferences)
            app.runWorkflow(existing, job: job)
            let id = try #require(app.jobIDs[note.id])
            app.runWorkflow(existing, job: job)
            #expect(app.jobIDs[note.id] == id)
            await app.jobs[note.id]?.value
            let result = try #require(app.meeting(note.id))
            #expect(!result.recap.isEmpty && result.utterances == existing.utterances)
            #expect(app.busy[note.id] == nil && result.warnings.isEmpty)
        }
    }
}
