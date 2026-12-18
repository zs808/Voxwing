import Foundation

extension ModelError {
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
                guard line.starts(with: "data:".utf8) else { continue }
                if !payload.isEmpty { payload.append(10) }
                payload.append(line.dropFirst(5))
                continue
            }
            guard !payload.isEmpty else { continue }
            defer { payload.removeAll(keepingCapacity: true) }
            guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  let type = event["type"] as? String else { throw ModelError.invalidResponse }
            switch type {
            case "response.output_item.added":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "reasoning",
                   !reasoningStarted && !answerStarted {
                    reasoningStarted = true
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
                let response = event["response"] as? [String: Any]
                let error = (response?["error"] ?? event["error"]) as? [String: Any]
                if let limit = ModelError.audioLimit(error ?? event) { throw limit }
                if (error?["code"] ?? event["code"]) as? String == "context_length_exceeded" {
                    throw ModelError.contextExceeded
                }
                throw ModelError.invalidResponse
            default: break
            }
        }
        throw ModelError.incomplete
    }
}
