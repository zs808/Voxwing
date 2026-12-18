import Foundation
import Synchronization
import Testing
@testable import FinchIntelligence

struct ResponsesStreamTests {
    private let config = ModelConfiguration(provider: .openAI, model: "gpt-6.3-astra", api: .responses,
                                            apiKey: UUID().uuidString)

    private func bytes(_ events: [String]) -> AsyncStream<UInt8> {
        AsyncStream { sink in
            for event in events {
                for byte in ("event: message\r\ndata: " + event + "\r\n\r\n").utf8 { sink.yield(byte) }
            }
            sink.finish()
        }
    }

    @Test func apiAlwaysStreamsIncludingRecapsWithoutCallbacks() async throws {
        let client = ModelClient(configuration: config) { request in
            let body = try request.bodyObject()
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(body["store"] as? Bool == false)
            #expect((body["reasoning"] as? [String: String])?["effort"] == "xhigh")
            let stream = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
            #expect((body["stream"] as? Bool ?? false) == stream)
            let messages = try #require(body["input"] as? [[String: Any]])
            let parts = try #require(messages.first?["content"] as? [[String: String]])
            #expect(stream)
            #expect(parts.contains(where: { $0["type"] == "input_text" }))
            return (Data(#"{"status":"completed","output_text":"Final"}"#.utf8), 200)
        }
        let clip = try makeClip()
        defer { try? FileManager.default.removeItem(at: clip) }
        let result = try await client.generate(instructions: "", input: "Test", audioURL: clip, onDelta: { _ in })
        #expect(result == "Final")
        #expect(try await client.generate(instructions: "", input: "Merge", audioURL: clip, onPhase: { _ in }) == "Final")
        #expect(try await client.generate(instructions: "", input: "Recap") == "Final")
    }

    @Test func onlyExplicitLimitErrorsPermitShorterRequests() async {
        for (event, expected) in [
            (#"{"type":"error","code":"audio_too_large"}"#, ModelError.audioTooLarge),
            (#"{"type":"response.failed","response":{"error":{"code":"audio_too_long"}}}"#, .audioDuration),
            (#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#, .outputLimit),
            (#"{"type":"response.cancelled"}"#, .incomplete),
            (#"{"type":"response.incomplete"}"#, .incomplete)
        ] {
            await #expect(throws: expected) {
                try await ResponsesStream.read(bytes([event]), limit: 8192, onDelta: { _ in })
            }
        }
    }

    @Test func streamSkipsCommentaryAndRequiresFinalResponse() async throws {
        let heard = Mutex("")
        let phases = Mutex<[ModelClient.RequestPhase]>([])
        let stream = bytes([
            #"{"type":"response.output_item.added","item":{"type":"message","id":"m1","phase":"commentary","role":"assistant"}}"#,
            #"{"type":"response.output_text.delta","item_id":"m1","delta":"ignore"}"#,
            #"{"type":"response.output_item.added","item":{"type":"reasoning","id":"r1"}}"#,
            #"{"type":"response.output_item.added","item":{"type":"reasoning","id":"r2"}}"#,
            #"{"type":"response.output_text.delta","item_id":"m2","delta":"会"}"#,
            #"{"type":"response.output_text.delta","item_id":"m2","delta":"议"}"#,
            #"{"type":"response.completed","response":{"status":"completed","output_text":"final"}}"#
        ])
        let output = try await ResponsesStream.read(stream, limit: 8192,
            onPhase: { stage in phases.withLock { $0.append(stage) } }) { delta in heard.withLock { $0 += delta } }
        #expect(phases.withLock { $0 } == [.reasoning, .answering])
        #expect(heard.withLock { $0 } == "会议")
        #expect((try JSONSerialization.jsonObject(with: output) as? [String: String])?["output_text"] == "final")
        for event in ["response.output_text.done", "response.incomplete", "response.cancelled"] {
            await #expect(throws: ModelError.incomplete) {
                _ = try await ResponsesStream.read(bytes([#"{"type":"\#(event)"}"#]), limit: 8192) { _ in }
            }
        }
        await #expect(throws: ModelError.invalidResponse) {
            _ = try await ResponsesStream.read(bytes(["invalid"]), limit: 3) { _ in }
        }
    }

    @Test func noSilentRetryOnExhaustedCreditsOrRateLimits() async {
        for code in ["credit_balance_exhausted", "insufficient_quota", "rate_limit_exceeded"] {
            let count = Mutex(0)
            let client = ModelClient(configuration: config) { _ in
                count.withLock { $0 += 1 }
                return (Data(#"{"error":{"code":"\#(code)"}}"#.utf8), 429)
            }
            let error: ModelError = code == "rate_limit_exceeded" ? .http(429) : .apiBalance
            await #expect(throws: error) { try await client.generate(instructions: "", input: "Recap") }
            #expect(count.withLock { $0 } == 1)
        }
    }
}
