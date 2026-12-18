import Foundation
import Testing
@testable import FinchIntelligence

struct HTTPProviderTests {
    @Test func openRouterAcceptsCustomAudioModelsAndProtectsDiscovery() async throws {
        let client = ModelClient(configuration: .init(provider: .openRouter, model: "vendor/custom", apiKey: "fixture")) {
            request in
            if request.httpMethod == "GET" {
                #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/models")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                return (Data("""
                {"data":[
                    {"id":"text","architecture":{"input_modalities":["text"]}},
                    {"id":"vendor/custom","name":"Voice","context_length":131072,"max_audio_duration_seconds":800,
                     "max_output_tokens":16384,"architecture":{"input_modalities":["audio","text"]}},
                    {"id":"image","architecture":{"output_modalities":["image"]}},
                    {"id":"unknown"},
                    {"id":"text"}
                ]}
                """.utf8), 200)
            }
            #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let body = try request.bodyObject()
            #expect(body["model"] as? String == "vendor/custom")
            #expect(body["provider"] as? [String: String] == ["data_collection": "deny"])
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.first?["role"] as? String == "system")
            #expect(messages.first?["content"] as? String == "Analyze.")
            let parts = try #require(messages.last?["content"] as? [[String: Any]])
            #expect(parts.first?["text"] as? String == "Clip")
            #expect(parts.last?["type"] as? String == "input_audio")
            #expect(parts.last?["input_audio"] as? [String: String] == ["format": "wav", "data": fixtureWAV])
            return (Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"  Success.  "}}]}"#.utf8), 200)
        }
        let models = try await client.models()
        #expect(models.map(\.id) == ["text", "unknown", "vendor/custom"])
        #expect(models.map(\.supportsAudio) == [false, nil, true])
        #expect(models.last?.name == "Voice")
        #expect(models.map(\.contextWindow) == [nil, nil, 131_072])
        #expect(models.last?.maxAudioSeconds == 800 && models.last?.maxOutputTokens == 16_384)
        let url = try makeClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await client.generate(instructions: "Analyze.", input: "Clip", audioURL: url)
        #expect(result == "Success.")
    }

    @Test(arguments: [
        "http://127.0.0.1:8080/v1", "http://localhost:5000/api/v1", "http://[::1]:9090/v1", "https://api.example/v1",
    ])
    func compatibleRootsAcceptHTTPSAndLoopback(_ root: String) async throws {
        let config = ModelConfiguration(provider: .compatible, model: "some/slug", baseURL: root + "/")
        let client = ModelClient(configuration: config) { request in
            let destination = root.replacingOccurrences(of: "localhost", with: "127.0.0.1")
            #expect(request.url?.absoluteString == destination + "/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try request.bodyObject()
            let messages = try #require(body["messages"] as? [[String: String]])
            #expect(messages.last?["content"] == "Text only")
            #expect(body["tools"] == nil)
            return (Data(#"{"choices":[{"message":{"content":[{"type":"text","text":"ok"}]}}]}"#.utf8), 200)
        }
        #expect(try await client.generate(instructions: "Summarize", input: "Text only") == "ok")
    }

    @Test(arguments: [
        "", "file:///etc", "http://example.test", "http://localhost.example", "http://127.0.0.1@example.test/v1",
        "https://" + "user:password@example.test", "https://example.test/v1?secret", "https://example.test/v1#fragment",
        "https://example.test:0/v1", "https://example.test:65536/v1", "https://example.test:9999999999999999999999/v1",
    ])
    func invalidRootsCannotReceiveAKeyOrRecording(_ root: String) async {
        let config = ModelConfiguration(provider: .compatible, model: "audio", baseURL: root, apiKey: "private")
        let client = ModelClient(configuration: config) { _ in
            Issue.record("An invalid root must fail before network I/O")
            throw ModelError.network
        }
        await #expect(throws: ModelError.invalidEndpoint) { try await client.models() }
        await #expect(throws: ModelError.invalidEndpoint) {
            try await client.generate(instructions: "Read.", input: "Text", audioURL: URL(fileURLWithPath: "/bad.wav"))
        }
    }

    @Test func knownOpenAIModelsAreOnlyHintsWhenModalitiesAreAbsent() async throws {
        let config = ModelConfiguration(provider: .openAI, api: .responses, apiKey: "fixture")
        let client = ModelClient(configuration: config) { request in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/models")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            return (Data(#"{"data":[{"id":"gpt-6.3-astra"},{"id":"new-model"},{"id":"other","input_modalities":["audio"]}]}"#.utf8), 200)
        }
        #expect(try await client.models().map(\.supportsAudio) == [true, nil, true])
    }

    @Test func failureDetailsNeverEchoSecretsOrPartialOutput() async {
        let cases: [(Int, ModelAPI, String, ModelError)] = [
            (401, .responses, #"{"error":{"message":"private"}}"#, .http(401)),
            (307, .chatCompletions, "", .http(307)),
            (429, .chatCompletions, "", .http(429)),
            (400, .responses, #"{"error":{"code":"context_length_exceeded","message":"private"}}"#, .contextExceeded),
            (400, .chatCompletions, #"{"error":"input length exceeds the context window"}"#, .contextExceeded),
            (400, .responses, #"{"error":{"code":400,"message":"This model's maximum context length is 8192 tokens. However, you requested 9700 tokens."}}"#, .contextExceeded),
            (400, .responses, #"{"error":{"message":"max_tokens exceeds the context window"}}"#, .http(400)),
            (400, .responses, #"{"error":{"param":"max_output_tokens","code":"context_length_exceeded"}}"#, .http(400)),
            (200, .responses, #"{"status":"incomplete","output_text":"private"}"#, .incomplete),
            (200, .responses, #"{"output":[{"type":"message","content":[{"type":"refusal","refusal":"private"}]}]}"#, .refused),
            (400, .responses, #"{"error":{"code":"audio_too_large"}}"#, .audioTooLarge),
            (422, .responses, #"{"error":{"message":"Audio input is too long"}}"#, .audioDuration),
            (200, .chatCompletions, #"{"choices":[{"finish_reason":"length","message":{"content":"private"}}]}"#, .outputLimit),
            (200, .chatCompletions, #"{"choices":[{"message":{"content":"  "}}]}"#, .noText),
            (200, .chatCompletions, #"{"error":{"message":"private"}}"#, .invalidResponse),
            (200, .responses, "private", .invalidResponse),
        ]
        for (status, api, body, expected) in cases {
            let config = ModelConfiguration(provider: api == .responses ? .openAI : .compatible, model: "model",
                                            api: api, baseURL: "https://example.test", apiKey: "private")
            #expect(!String(reflecting: config).contains("private"))
            let client = ModelClient(configuration: config) { _ in (Data(body.utf8), status) }
            do {
                _ = try await client.generate(instructions: "", input: "private")
                Issue.record("Failure response became a successful model answer")
            } catch {
                #expect(error as? ModelError == expected)
                #expect(!error.localizedDescription.contains("private"))
            }
        }
    }

    @Test func incompleteOrInternalMessagesAreExcludedFromAnswers() async throws {
        let config = ModelConfiguration(provider: .compatible, model: "custom", api: .responses, baseURL: "https://example.test/api")
        let client = ModelClient(configuration: config) { request in
            #expect(request.url?.absoluteString == "https://example.test/api/responses")
            return (Data("""
            {"output":[
               {"type":"message","phase":"commentary","content":[{"type":"output_text","text":"checking"}]},
               {"type":"message","phase":"final_answer","content":[{"type":"output_text","text":"answer"}]}
            ]}
            """.utf8), 200)
        }
        #expect(try await client.generate(instructions: "", input: "question") == "answer")
    }

    @Test func generationRequiresModelAndValidKeyForManagedAPIs() async {
        for provider in [ModelProvider.openAI, .openRouter] {
            for key in ["", " ", "token\r\nAnother: header"] {
                let config = ModelConfiguration(provider: provider, model: "test", apiKey: key)
                let client = ModelClient(configuration: config) { _ in
                    Issue.record("Invalid credentials reached a transport")
                    throw ModelError.network
                }
                await #expect(throws: ModelError.invalidKey) { try await client.generate(instructions: "", input: "a") }
            }
            let client = ModelClient(configuration: .init(provider: provider, apiKey: "fixture"))
            await #expect(throws: ModelError.missingModel) { try await client.generate(instructions: "", input: "a") }
        }
    }

    @Test func deadlinesAndCancellationStopOutstandingWork() async {
        let transport: ModelClient.SendRequest = { _ in
            try await Task.sleep(for: .seconds(30))
            throw ModelError.network
        }
        let config = ModelConfiguration(provider: .openAI, apiKey: "fixture", timeout: 0.02)
        let client = ModelClient(configuration: config, sendRequest: transport)
        await #expect(throws: ModelError.timedOut) { try await client.models() }
        let task = Task { try await client.models() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
