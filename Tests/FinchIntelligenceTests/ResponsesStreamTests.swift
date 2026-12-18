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

    @Test func waitingIsNotReasoningAndReasoningIsIncludedInOutput() async throws {
        let receipts = Mutex<[ModelRequest]>([])
        try await ModelRequest.$observe.withValue({ value in receipts.withLock { $0.append(value) } }) {
            let probe = RequestProbe(provider: .openAI, audio: true)
            probe.response(200)
            let events = bytes([
                #"{"type":"response.created","response":{"id":"private"}}"#,
                #"{"type":"response.output_item.added","item":{"type":"reasoning","id":"r"}}"#,
                #"{"type":"response.output_text.delta","delta":"sensitive words"}"#,
                #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":100,"output_tokens":50,"output_tokens_details":{"reasoning_tokens":30},"total_tokens":150}}}"#
            ])
            try await ModelRequest.$current.withValue(probe) {
                _ = try await ResponsesStream.read(events, limit: 4096) { _ in }
            }
            probe.finish()
        }
        let values = receipts.withLock { $0 }
        try #require(values.count == 5)
        #expect(values[0].firstResponse == nil && values[1].firstResponse != nil && values[1].reasoningStarted == nil)
        #expect(values[2].reasoningStarted != nil && values[2].firstText == nil)
        #expect(values[3].firstText != nil && values[3].running)
        #expect(values[4].total == 150 && values[4].reasoning == 30 && values[4].output == 50)
        #expect(!values[4].running && values[4].error == nil)
        let log = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
        #expect(!log.contains("private") && !log.contains("sensitive"))
    }

    @Test func streamErrorsPreserveSafeCodesWithoutServerText() async throws {
        for (code, expected) in [("rate_limit_exceeded", ModelError.http(429)), ("insufficient_quota", .apiBalance),
                                 ("server_error", .serviceUnavailable), ("private-name", .invalidResponse)] {
            let receipts = Mutex<[ModelRequest]>([])
            await ModelRequest.$observe.withValue({ value in receipts.withLock { $0.append(value) } }) {
                let probe = RequestProbe(provider: .openAI, audio: true)
                let stream = bytes([#"{"type":"response.failed","response":{"error":{"code":"\#(code)","message":"private words"}}}"#])
                await ModelRequest.$current.withValue(probe) {
                    await #expect(throws: expected) {
                        _ = try await ResponsesStream.read(stream, limit: 4096) { _ in }
                    }
                }
                probe.finish(expected)
            }
            let receipt = try #require(receipts.withLock { $0.last })
            #expect(receipt.code == (code == "private-name" ? nil : code))
            #expect(receipt.total == nil && receipt.error != nil)
            #expect(!String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self).contains("private"))
        }
    }

    @Test func transportAndServiceLimitsBothStopScheduling() async throws {
        for (status, code, expected) in [(429, "server_error", ModelError.http(429)),
                                         (400, "rate_limit_exceeded", .http(429)),
                                         (400, "insufficient_quota", .apiBalance)] {
            let client = ModelClient(configuration: config) { _ in
                (Data(#"{"error":{"code":"\#(code)"}}"#.utf8), status)
            }
            await #expect(throws: expected) {
                _ = try await client.generate(instructions: "", input: "test")
            }
        }
    }

    @Test func generateCapturesTokenUsageEvenWithoutAPreview() async throws {
        let client = ModelClient(configuration: config) { _ in
            (Data(#"{"status":"completed","output_text":"ok","usage":{"input_tokens":17,"output_tokens":12,"output_tokens_details":{"reasoning_tokens":8}}}"#.utf8), 200)
        }
        let receipts = Mutex<[ModelRequest]>([])
        try await ModelRequest.$observe.withValue({ value in receipts.withLock { if !value.running { $0.append(value) } } }) {
            _ = try await client.generate(instructions: "", input: "test")
        }
        let values = receipts.withLock { $0 }
        #expect(values.count == 1 && values.first?.total == 29 && values.first?.reasoning == 8)
        #expect(values.first?.firstResponse != nil && values.first?.status == 200)
    }
}
