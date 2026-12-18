import Foundation

extension ModelError {
    static func serviceFailure(_ details: [String: Any]) -> Self? {
        let code = details["code"] as? String
        if code == "rate_limit_exceeded" { return .http(429) }
        if code == "insufficient_quota" || code == "credit_balance_exhausted" { return .apiBalance }
        if code == "invalid_api_key" { return .invalidKey }
        if code == "server_error" || code == "overloaded" || code == "service_unavailable" { return .serviceUnavailable }
        if code == "request_timeout" { return .timedOut }
        return nil
    }

    static func audioLimit(_ error: [String: Any]) -> Self? {
        let code = error["code"] as? String
        let message = (error["message"] as? String ?? error["error"] as? String ?? "").lowercased()
        if code == "audio_too_long" || code == "audio_duration_exceeded" ||
            message.contains("audio input is too long") || message.contains("audio duration exceeds") {
            return .audioDuration
        }
        if code == "audio_too_large" || message.contains("audio_too_large") ||
            message.contains("audio input is too large") { return .audioTooLarge }
        return nil
    }

    static func incompleteReason(_ response: [String: Any]?) -> Self {
        let details = response?["incomplete_details"] as? [String: Any]
        return details?["reason"] as? String == "max_output_tokens" ? .outputLimit : .incomplete
    }
}

/// Only a completed Responses object can be used as the final transcript.
/// A truncated stream must never trigger a second, potentially billable request.
enum ResponsesStream {
    static func read<Bytes: AsyncSequence>(_ bytes: Bytes, limit: Int, onPhase: ModelClient.PhaseHandler? = nil,
                                          onDelta: ModelClient.AnswerDelta) async throws -> Data
        where Bytes.Element == UInt8 {
        var count = 0
        var line = Data()
        var payload = Data()
        var namedFailure: String?
        var ignored = Set<String>()
        var reasoningStarted = false
        var answerStarted = false
        for try await byte in bytes {
            count += 1
            guard count <= limit else { throw ModelError.invalidResponse }
            if byte != 10 {
                line.append(byte)
                continue
            }
            try Task.checkCancellation()
            if line.last == 13 { line.removeLast() }
            defer { line.removeAll(keepingCapacity: true) }
            if !line.isEmpty {
                if line.starts(with: "event:".utf8) {
                    let name = String(decoding: line.dropFirst(6), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    namedFailure = name == "error" || name == "response.failed" ? name : nil
                    continue
                }
                guard line.starts(with: "data:".utf8) else { continue }
                if !payload.isEmpty { payload.append(10) }
                payload.append(line.dropFirst(5))
                continue
            }
            defer { namedFailure = nil }
            guard !payload.isEmpty else { continue }
            defer { payload.removeAll(keepingCapacity: true) }
            guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  let type = namedFailure ?? (event["type"] as? String) else {
                ModelRequest.current?.issue(String(localized: "The response stream contained an unreadable event."))
                throw ModelError.invalidResponse
            }
            let response = event["response"] as? [String: Any]
            if ["response.completed", "response.incomplete", "response.failed", "response.cancelled", "error"].contains(type) {
                ModelRequest.current?.usage(response?["usage"] ?? event["usage"])
            }
            switch type {
            case "response.output_item.added":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "reasoning",
                   !reasoningStarted && !answerStarted {
                    reasoningStarted = true
                    ModelRequest.current?.reasoning()
                    onPhase?(.reasoning)
                }
                if let item = event["item"] as? [String: Any], let id = item["id"] as? String,
                   item["type"] as? String != "message" || item["role"] as? String != "assistant" ||
                   (item["phase"] as? String ?? "final_answer") != "final_answer" {
                    ignored.insert(id)
                }
            case "response.output_text.delta":
                if !ignored.contains(event["item_id"] as? String ?? ""), let text = event["delta"] as? String {
                    if !answerStarted && !text.isEmpty {
                        answerStarted = true
                        ModelRequest.current?.answering()
                        onPhase?(.answering)
                    }
                    onDelta(text)
                }
            case "response.completed":
                guard let result = event["response"] as? [String: Any],
                      result["status"] as? String == "completed" else { throw ModelError.incomplete }
                return try JSONSerialization.data(withJSONObject: result)
            case "response.incomplete":
                throw ModelError.incompleteReason(event["response"] as? [String: Any])
            case "response.cancelled":
                throw ModelError.incomplete
            case "response.failed", "error":
                throw failure(event)
            default: break
            }
        }
        throw ModelError.incomplete
    }

    static func failure(_ event: [String: Any]) -> ModelError {
        ModelRequest.current?.openAIError(event)
        let response = event["response"] as? [String: Any]
        let error = (response?["error"] ?? event["error"]) as? [String: Any]
        let code = (error?["code"] ?? event["code"]) as? String
        let failure = ModelError.serviceFailure(error ?? event) ?? ModelError.audioLimit(error ?? event)
            ?? (code == "context_length_exceeded" ? ModelError.contextExceeded : nil)
        ModelRequest.current?.issue(failure?.localizedDescription ?? String(localized: "The provider reported a failed streaming request."), code: code)
        return failure ?? .invalidResponse
    }
}
