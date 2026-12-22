import AVFoundation
import CryptoKit
@testable import FinchEngine
@testable import FinchIntelligence
import Foundation
import Synchronization
import Testing

/// The fixture binds a random port on IPv4 loopback only. These requests go
/// through the same URLSession and media conversion used by the desktop app.
struct LoopbackTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_LOOPBACK_TEST"] == "1"))
    func localAudioToEncryptedRecap() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: root, key: SymmetricKey(size: .bits256))
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "scripts/loopback-fixture.py")
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", "-u", fixture.path]
        process.standardOutput = pipe
        process.currentDirectoryURL = root
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let data = pipe.fileHandleForReading.availableData
        let port = try #require(UInt16(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let server = "http://localhost:\(port)"
        var original = Meeting(title: "Private event", origin: .imported)
        original.notes = "Do not disclose"
        original.localOnly = true
        original.tracks = [.imported]
        try vault.save(original)
        let journal = RequestJournal(vault: vault, id: original.id)
        try await ModelRequest.$observe.withValue({ journal.record($0) }) {
            try await checkResponsesStream(server: server, directory: root)
        }
        let history = try await RequestJournal.load(original.id, vault: vault)
        #expect(history.map(\.requestID) == ["req_stream_Recap", "req_stream_Stream_failure", "req_json_503",
                                             "req_json_401", "req_json_200", "req_stream_Interrupt",
                                             "req_stream_Named_failure", "req_json_200"])
        try #require(history.count == 8)
        for row in history {
            let upload = try #require(row.uploadDuration)
            let wait = try #require(row.afterUpload)
            #expect(upload >= 0 && wait >= 0 && upload + wait <= row.elapsed + 0.05)
        }
        #expect(history[0].error == nil && history[0].providerMessage == nil)
        #expect(history[1].status == 200 && history[1].code == "stream_error")
        #expect(history[1].providerMessage == "Failed to start stream.")
        #expect(history[2].providerMessage == "Service temporarily unavailable." && history[2].code == "backend_error")
        #expect(history[3].providerMessage == "Incorrect API key provided: [redacted]")
        #expect(history[4].code == "insufficient_quota" && history[4].providerMessage == "private")
        #expect(history[5].error != nil && history[5].providerMessage == nil)
        #expect(history[6].providerMessage == "Named error." && history[6].code == "request_timeout")
        #expect(history[7].providerMessage == "Error in JSON." && history[7].code == "server_error")
        let track = vault.audio(.imported, for: original.id)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: track, settings: format.settings)
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        block.frameLength = 32_000
        let samples = try #require(block.floatChannelData?[0])
        for frame in 0..<32_000 { samples[frame] = sin(Float(frame) * 0.1) / 2 }
        try file.write(from: block)
        file.close()

        let compatible = ModelConfiguration(provider: .localCompatible, model: "review", baseURL: server + "/v1",
                                            timeout: 10, speech: .init(model: "speech", output: .speakers))
        let ollama = ModelConfiguration(provider: .ollama, model: "voice", baseURL: server, timeout: 10)
        for config in [compatible, ollama] {
            let client = ModelClient(configuration: config)
            let catalog = try await client.models()
            #expect(catalog.contains { $0.id == (config.provider == .ollama ? "voice:latest" : "review") })
            let engine = NotebookIntelligence(config: config)
            let transcript = try await engine.transcribe(original, vault: vault)
            var note = transcript.applying(to: original)
            try #require(note.speakers.count == 2 && note.utterances.count == 2)
            #expect(note.utterances.last?.text == "I can do Friday.")
            // Both short audio segments contain more than two characters.
            // The stub returns p2 even if no such speaker was sent.
            #expect(note.shortTurnIDs.isEmpty)
            var brief = note
            brief.utterances[1].text = "OK."
            #expect(brief.shortTurnIDs == [brief.utterances[1].id])
            let uncertain = try await engine.summarize(brief, options: RecapOptions(mode: .device))
            #expect(uncertain.items.first?.owner == nil)
            #expect(uncertain.items.first?.citation == note.utterances.last?.id)
            brief.utterances[1].reviewedSpeaker = brief.utterances[1].speaker
            #expect(brief.shortTurnIDs.isEmpty)
            let result = try await engine.summarize(note, options: RecapOptions(mode: .device))
            note.replaceRecap(result)
            let task = try #require(note.recap.items.first)
            #expect(task.owner == note.speakers.last?.id)
            #expect(task.citation == note.utterances.last?.id)
            try vault.save(note)
            #expect(try vault.load().meetings.first?.recap == result)
        }
    }

    private func checkResponsesStream(server: String, directory: URL) async throws {
        let endpoint = try #require(URL(string: "\(server)/v1/responses"))
        let provider = HTTPProvider(configuration: .init(provider: .openAI, model: "gpt-6.3-astra",
                                                         apiKey: "fixture", timeout: 10)) { request, phase, delta in
            #expect(request.url?.path == endpoint.path)
            var loopback = request
            loopback.url = endpoint
            loopback.setValue(nil, forHTTPHeaderField: "Authorization")
            return try await HTTPProvider.send(loopback, onPhase: phase, onDelta: delta)
        }
        let audio = directory.appending(path: "synthetic.wav")
        let file = try AudioFiles.writableFile(audio)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_000))
        buffer.frameLength = 32_000
        buffer.int16ChannelData?[0].update(repeating: 10, count: 32_000)
        try file.write(from: buffer)
        file.close()
        let deltas = Mutex<[String]>([])
        let result = try await provider.generate(instructions: "", input: "Transcript", audioURL: audio,
                                                 onDelta: { delta in deltas.withLock { $0.append(delta) } })
        #expect(deltas.withLock { $0 } == ["第", "一句"])
        #expect(result == "completed")
        let observed: (String) async throws -> String = { input in
            let probe = RequestProbe(provider: .openAI, audio: false)
            do {
                let value = try await ModelRequest.$current.withValue(probe) {
                    try await provider.generate(instructions: "", input: input, audioURL: nil, onDelta: nil)
                }
                probe.finish()
                return value
            } catch {
                probe.finish(error)
                throw error
            }
        }
        let recap = try await observed("Recap")
        #expect(recap == "completed")
        let full = try await provider.generate(instructions: "", input: "JSON complete", audioURL: nil, onDelta: nil)
        #expect(full == "verified")
        for (input, error) in [("Stream failure", ModelError.invalidResponse), ("Server failure", .http(503)),
                               ("Denied", .http(401)), ("JSON error", .apiBalance), ("Interrupt", .incomplete),
                               ("Named failure", .timedOut), ("Flat error", .serviceUnavailable)] {
            await #expect(throws: error) { try await observed(input) }
        }
        for (input, error) in [("JSON partial", ModelError.outputLimit), ("JSON missing completion", .invalidResponse)] {
            await #expect(throws: error) {
                try await provider.generate(instructions: "", input: input, audioURL: nil, onDelta: nil)
            }
        }
    }
}
