import Foundation
import Testing
@testable import FinchIntelligence

struct ModelClientTests {
    @Test(arguments: [0.0, -1.0, .nan, .infinity, Double.greatestFiniteMagnitude])
    func invalidTimeoutCannotStartARequest(_ seconds: TimeInterval) async {
        let config = ModelConfiguration(provider: .openRouter, timeout: seconds)
        let client = ModelClient(configuration: config) { _ in
            Issue.record("Invalid deadline started a model request")
            throw ModelError.network
        }
        await #expect(throws: ModelError.timedOut) { try await client.models() }
    }

    @Test func rejectsUnrelatedFilesSymlinksAndOversizedClipsBeforeSending() async throws {
        let url = try makeClip()
        let symlink = url.deletingLastPathComponent().appendingPathComponent("\(UUID()).wav")
        defer {
            try? FileManager.default.removeItem(at: symlink)
            try? FileManager.default.removeItem(at: url)
        }
        let config = ModelConfiguration(provider: .openAI, model: "fixture", apiKey: "test")
        let client = ModelClient(configuration: config) { _ in
            Issue.record("Invalid audio reached the transport")
            throw ModelError.network
        }
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        for badURL in [symlink, try #require(URL(string: "https://example.test/a.wav"))] {
            await #expect(throws: ModelError.invalidAudio) {
                try await client.generate(instructions: "", input: "x", audioURL: badURL)
            }
        }
        try Data("private text".utf8).write(to: url)
        await #expect(throws: ModelError.invalidAudio) {
            try await client.generate(instructions: "", input: "x", audioURL: url)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(config.audioByteLimit + 1))
        try handle.close()
        await #expect(throws: ModelError.audioTooLarge) {
            try await client.generate(instructions: "", input: "x", audioURL: url)
        }
    }

    @Test func unavailableAppleModelFailsWithoutFallbackToCloud() async throws {
        let client = ModelClient(configuration: .init(provider: .apple)) { _ in
            Issue.record("The Apple provider must never contact an HTTP fallback")
            throw ModelError.network
        }
        if ModelClient.appleAvailable {
            #expect(try await client.models().first?.supportsAudio == false)
        } else {
            await #expect(throws: ModelError.appleUnavailable) { try await client.models() }
            await #expect(throws: ModelError.appleUnavailable) { try await client.generate(instructions: "", input: "x") }
        }
    }

    @Test func openAIResponsesUsesInlineAudioAndDoesNotStore() async throws {
        let reference = Data("ID3".utf8) + Data(repeating: 7, count: 1024)
        let config = ModelConfiguration(
            provider: .openAI, model: "gpt-6.3-astra", api: .chatCompletions,
            baseURL: "https://different.example/v1", apiKey: "fixture"
        )
        let client = ModelClient(configuration: config) { request in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let body = try request.bodyObject()
            #expect(body["model"] as? String == "gpt-6.3-astra")
            #expect(body["store"] as? Bool == false)
            #expect(body["stream"] as? Bool == true)
            #expect(body["instructions"] as? String == "Transcribe.")
            let messages = try #require(body["input"] as? [[String: Any]])
            let user = try #require(messages.first)
            #expect(user["role"] as? String == "user")
            let parts = try #require(user["content"] as? [[String: String]])
            #expect(parts.contains(["type": "input_text", "text": "Clip one."]))
            #expect(parts.contains(["type": "input_audio", "audio_url": "data:audio/wav;base64," + fixtureWAV]))
            #expect(parts.compactMap { $0["audio_url"] } == [
                "data:audio/mpeg;base64," + reference.base64EncodedString(), "data:audio/wav;base64," + fixtureWAV
            ])
            return (Data("""
            {"status":"completed","output":[
                {"type":"reasoning","summary":[{"text":"private"}]},
                {"type":"message","role":"assistant","content":[
                    {"type":"output_text","text":"One."},
                    {"type":"output_text","text":"Two."}
                ]}
            ]}
            """.utf8), 200)
        }
        let url = try makeClip()
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: ModelError.audioUnsupported) {
            try await client.generate(instructions: "Transcribe.", input: "Clip one.", references: [reference])
        }
        let text = try await client.generate(instructions: "Transcribe.", input: "Clip one.", audioURL: url,
                                             references: [reference])
        #expect(text == "One.\nTwo.")
    }

    @Test func appleRejectsAudioWithoutContactingAnEndpoint() async {
        let client = ModelClient(configuration: .init(provider: .apple)) { _ in
            Issue.record("Local processing must never send an HTTP request")
            throw ModelError.network
        }
        await #expect(throws: ModelError.audioUnsupported) {
            try await client.generate(instructions: "", input: "Hi", audioURL: URL(fileURLWithPath: "/missing.wav"))
        }
    }
}

// Mono PCM16 at 24 kHz with one silent sample.
let fixtureWAV = "UklGRiYAAABXQVZFZm10IBAAAAABAAEAwF0AAIC7AAACABAAZGF0YQIAAAAAAA=="

func makeClip() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    try #require(Data(base64Encoded: fixtureWAV)).write(to: url)
    return url
}

extension URLRequest {
    func bodyObject() throws -> [String: Any] {
        let data = try #require(httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
