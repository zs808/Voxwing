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

    @Test func otherProvidersPreserveSafeCodesWithoutServerText() async throws {
        for (code, expected) in [("rate_limit_exceeded", ModelError.http(429)), ("insufficient_quota", .apiBalance),
                                 ("server_error", .serviceUnavailable), ("private-name", .invalidResponse)] {
            let receipts = Mutex<[ModelRequest]>([])
            await ModelRequest.$observe.withValue({ value in receipts.withLock { $0.append(value) } }) {
                let probe = RequestProbe(provider: .compatible, audio: true)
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

    @Test func openAIErrorsKeepOnlyRedactedDiagnostics() async throws {
        let secret = UUID().uuidString
        let events = [
            #"{"type":"error","code":"stream_timeout","message":"Timed out. Bearer sample_value. [\#(secret)]","request_id":"req_flat"}"#,
            #"{"type":"response.failed","response":{"id":"resp_not_request","error":{"code":"unexpected_upstream","message":"Service failed. sk-proj-example123 org-example45 a@example.net data:audio/wav;base64,ABCDE prompt: private source"}}}"#,
        ]
        for (index, event) in events.enumerated() {
            let receipts = Mutex<[ModelRequest]>([])
            await ModelRequest.$observe.withValue({ value in receipts.withLock { $0.append(value) } }) {
                let probe = RequestProbe(provider: .openAI, audio: true, credential: secret)
                probe.response(200)
                let stream = bytes([event])
                await ModelRequest.$current.withValue(probe) {
                    await #expect(throws: ModelError.invalidResponse) {
                        _ = try await ResponsesStream.read(stream, limit: 4096) { _ in }
                    }
                }
                probe.finish(ModelError.invalidResponse)
            }
            let value = try #require(receipts.withLock { $0.last })
            #expect(value.code == (index == 0 ? "stream_timeout" : "unexpected_upstream"))
            #expect(value.requestID == (index == 0 ? "req_flat" : nil))
            let message = try #require(value.providerMessage)
            #expect(message.hasPrefix(index == 0 ? "Timed out." : "Service failed."))
            #expect(message.contains("[redacted]"))
            let saved = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            for privateValue in [secret, "sample_value", "example", "private source", "ABCDE", "resp_not_request"] {
                #expect(!saved.contains(privateValue))
            }
        }
    }

    @Test func networkTimingDoesNotCountUploadAsWaitingOrInferMissingMeasurements() throws {
        let records = Mutex<[ModelRequest]>([])
        let start = Date(timeIntervalSince1970: 0)
        ModelRequest.$observe.withValue({ row in records.withLock { if !row.running { $0.append(row) } } }) {
            for (end, response) in [(3.0, 45.0), (5, 47), (5, 2), (-1, 3)] {
                let probe = RequestProbe(provider: .openAI, audio: true)
                probe.networkTiming(start: start, end: start.addingTimeInterval(end), firstByte: start.addingTimeInterval(response))
                probe.finish()
            }
        }
        let rows = records.withLock { $0 }
        #expect(rows.map(\.uploadDuration) == [3, 5, 5, nil])
        #expect(rows.map(\.afterUpload) == [42, 42, nil, nil])
        #expect(rows.allSatisfy { $0.reasoningStarted == nil })
    }

    @Test func metadataAndEchoedRequestBodiesCannotBypassRedaction() throws {
        for marker in ["sess-example", "org-example45", "proj_example", "nested_sk-example"] {
            for echo in [#"{"type":"input_text","text":"private"}"#, #"{"input":"private"}"#,
                         #"{"messages":[{"content":"private"}]}"#] {
                let records = Mutex<[ModelRequest]>([])
                ModelRequest.$observe.withValue({ value in records.withLock { $0.append(value) } }) {
                    let probe = RequestProbe(provider: .openAI, audio: true)
                    probe.response(400, requestID: marker)
                    probe.openAIError(["code": marker, "message": "Invalid value: \(echo)", "request_id": marker])
                    probe.finish(ModelError.http(400))
                }
                let row = try #require(records.withLock { $0.last })
                #expect(row.requestID == nil && row.code == nil)
                let message = try #require(row.providerMessage)
                #expect(message.hasPrefix("Invalid value:") && !message.contains("private"))
            }
        }
    }

    @Test func oldReceiptsRemainReadableAndMalformedIDsAreNotSaved() throws {
        let receipts = Mutex<[ModelRequest]>([])
        ModelRequest.$observe.withValue({ value in receipts.withLock { $0.append(value) } }) {
            let probe = RequestProbe(provider: .openAI, audio: true)
            probe.response(502, requestID: "bad\nheader")
            probe.openAIError(["error": ["message": String(repeating: "故障", count: 2_000),
                                          "code": "private words", "request_id": "not an id"]])
            probe.finish(ModelError.http(502))
        }
        let values = receipts.withLock { $0 }
        let final = try #require(values.last)
        #expect(final.code == nil && final.requestID == nil && final.providerMessage?.count == 2049)
        let old = try JSONEncoder().encode(values[0])
        #expect(!String(decoding: old, as: UTF8.self).contains("requestID"))
        let restored = try JSONDecoder().decode(ModelRequest.self, from: old)
        #expect(restored.requestID == nil && restored.providerMessage == nil)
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
