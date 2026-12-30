import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchAudio
@testable import FinchEngine
@testable import Voxwing

/// Synthetic PCM, a scratch notebook and a deterministic generation callback.
/// No device, provider, Keychain or live notebook is used.
@MainActor @Suite
struct ProviderCaptureTests {
    @Test func liveWindowsShareFileLimitsAndRespectTheChosenWriter() async throws {
        var settings = Preferences()
        settings.writer = .codex
        settings.transcriptionSeconds = 30
        settings.writer = .openAI
        settings.transcriptionSeconds = 900
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "test", maxAudioSeconds: 600))
        let plan = CapturePlan(mode: .live, options: settings, engine: engine, fullPass: false)
        #expect(await plan.liveWindows(room: true, microphone: true) == [.microphone: 600])
        #expect(await plan.liveWindows(room: false, microphone: false) == [.system: 600])
        settings.transcriptionSeconds = 120
        let manual = CapturePlan(mode: .live, options: settings, engine: engine, fullPass: false)
        #expect(await manual.liveWindows(room: false, microphone: true) == [.system: 120, .microphone: 120])
        let limited = NotebookIntelligence(config: .init(provider: .codex, model: "test", maxOutputTokens: 4_000))
        #expect(await limited.liveClipSeconds(requested: 0, mine: false) == 180)
    }

    @Test func sizeRejectionDividesOnlyThatWindowAndKeepsAbsoluteTime() async throws {
        let calls = Mutex<[Range<Double>]>([])
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "test")) { _, _, url in
            let range = try #require(ModelRequest.clips.first?.range)
            calls.withLock { $0.append(range) }
            let file = try #require(url)
            #expect(try AudioFiles.duration(file) == range.upperBound - range.lowerBound)
            if range == 20..<40 { throw ModelError.audioDuration }
            return #"{"segments":[{"start":0,"end":0.5,"text":"Speech"}]}"#
        }
        let starts = Mutex<[Double]>([])
        let note = Meeting(title: "Sample", origin: .room)
        for offset in [0, 20, 40] {
            let clip = RecordedClip(source: .microphone, frame: Int64(offset * 16_000),
                                    pcm: Data(repeating: 5, count: offset == 40 ? 224_000 : 640_000))
            try await engine.transcribeLive(clip, for: note, requested: 0) { lines in
                starts.withLock { $0.append(contentsOf: lines.map(\.start)) }
            }
        }
        #expect(calls.withLock { $0 } == [0..<20,20..<40,20..<30,30..<40,40..<47])
        #expect(starts.withLock { $0 } == [0,20,30,40])
        #expect(await engine.liveClipSeconds(requested: 0, mine: false) == 10)
        #expect(await engine.liveClipSeconds(requested: 60, mine: false) == 60)
    }

    @Test(arguments: [CaptureMode.live, .after])
    func endOfCallProcessesEveryPendingClipBeforeSummary(mode: CaptureMode) async throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: path, key: SymmetricKey(size: .bits256))
        let app = Workspace(demo: false)
        app.vault = vault
        app.sessionGate = SessionGate(consoleReady: { true })
        app.preferences.lifetime = .onTranscript
        defer { app.shutdown(); try? FileManager.default.removeItem(at: path) }
        var note = Meeting(title: "Private event", origin: .call)
        note.invitees = ["Private name"]
        note.notes = "Keep this private"
        note.tracks = [.system, .microphone]
        note.duration = 12
        try #require(app.insert(note))
        for track in note.tracks {
            let file = try AudioFiles.writableFile(vault.audio(track, for: note.id))
            let block = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 192_000))
            block.frameLength = 192_000
            let sample = try #require(block.int16ChannelData?[0])
            sample.update(repeating: track == .microphone ? 9 : 8, count: 192_000)
            try file.write(from: block)
            file.close()
        }
        let calls = Mutex<[String]>([])
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "test")) { _, input, url in
            try Task.checkCancellation()
            #expect(!input.contains("Private event"))
            #expect(!input.contains("Private name"))
            #expect(!input.contains("Keep this private"))
            if let url {
                try await Task.sleep(for: .milliseconds(5))
                let i = calls.withLock { list in list.append("audio"); return list.count }
                #expect(try AudioFiles.duration(url) > 0.9)
                if i == 1 { return #"{"segments":[{"speaker":"A","start":0,"end":0.97,"text":"First phrase."}]}"# }
                return #"{"segments":[{"speaker":"A","start":0,"end":0.83,"text":"Second phrase."}]}"#
            }
            calls.withLock { $0.append("text") }
            #expect(input.contains("First phrase.") && input.contains("Second phrase."))
            return #"{"overview":"Both speakers spoke.","items":[{"kind":"action","body":"Review this","line":2,"owner":"p2"}]}"#
        }
        var settings = Preferences()
        settings.writer = .codex
        settings.workflow.after.summarize = true
        app.preferences.workflow.after.summarize = true
        let plan = CapturePlan(mode: mode, options: settings, engine: engine, fullPass: mode == .after)
        let live = LiveSession(id: note.id, app: nil, microphone: true, room: false, plan: plan)
        app.beginCaptioning(live)
        if let clips = live.clips {
            clips.send(RecordedClip(source: .system, frame: 96_000, pcm: Data(repeating: 3, count: 32_000)))
            clips.send(RecordedClip(source: .microphone, frame: 16_000, pcm: Data(repeating: 4, count: 32_000)))
            clips.finish()
        }
        try await app.finishCapture(live)
        let result = try #require(try vault.load().meetings.first)
        #expect(calls.withLock { $0 } == ["audio", "audio", "text"])
        #expect(result.notes == note.notes)
        #expect(result.duration == 12 && result.speakers.count == 2)
        #expect(result.recap.overview == "Both speakers spoke.")
        #expect(result.utterances.count == 2)
        #expect(result.recap.items.first?.citation == result.utterances.last?.id)
        if mode == .live {
            #expect(result.utterances.map(\.start) == [1, 6])
            #expect(result.utterances.first?.track == .microphone && result.speakers.first?.isMe == true)
            #expect(result.tracks.count == 2 && result.transcriptComplete == false)
            app.applyRetention()
            #expect(app.meeting(note.id)?.tracks.count == 2)
        } else {
            #expect(result.transcriptComplete == true && result.tracks.isEmpty)
        }
    }

    @Test func aFailedCaptionDoesNotDiscardTheEarlierTextOrSendAnAutomaticRetry() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let app = Workspace(demo: false)
        app.vault = try NotebookVault(directory: folder, key: SymmetricKey(size: .bits256))
        app.sessionGate = SessionGate(consoleReady: { true })
        defer { app.shutdown(); try? FileManager.default.removeItem(at: folder) }
        let note = Meeting(title: "Interrupted call", origin: .call)
        try #require(app.insert(note))
        let count = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "test")) { _, _, _ in
            let request = count.withLock { $0 += 1; return $0 }
            if request == 1 { return #"{"segments":[{"start":0,"end":0.5,"text":"Safe text."}]}"# }
            throw ModelError.timedOut
        }
        var settings = Preferences()
        settings.writer = .codex
        let plan = CapturePlan(mode: .live, options: settings, engine: engine, fullPass: true)
        let live = LiveSession(id: note.id, app: nil, microphone: true, room: false, plan: plan)
        app.beginCaptioning(live)
        let clips = try #require(live.clips)
        for i in 0..<4 {
            clips.send(RecordedClip(source: .system, frame: Int64(i * 16_000), pcm: Data(repeating: 3, count: 32_000)))
        }
        clips.finish()
        try await app.finishCapture(live)
        #expect(!live.delivering)
        #expect(count.withLock { $0 } == 2)
        #expect(app.meeting(note.id)?.utterances.first?.text == "Safe text.")
        #expect(app.meeting(note.id)?.warnings.first?.contains("timed out") == true)
    }
}
