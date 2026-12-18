import Foundation
import Synchronization

/// A private receipt. Only selected, sanitized diagnostics from OpenAI can
/// accompany the local reason. Never serialize a response body or headers.
public struct ModelRequest: Codable, Identifiable, Sendable {
    public struct Clip: Codable, Sendable {
        public let track: String
        public let range: Range<Double>
        public let piece: Int?
        public init(_ track: String, _ range: Range<Double>) {
            self.track = track
            self.range = range
            self.piece = ModelRequest.piece
        }
    }

    @TaskLocal public static var observe: (@Sendable (ModelRequest) -> Void)?
    @TaskLocal public static var clips: [Clip] = []
    @TaskLocal public static var piece: Int?
    @TaskLocal static var current: RequestProbe?

    public let id: UUID
    public let started: Date
    public let provider: ModelProvider
    public let audio: Bool
    public let clip: Clip?
    public internal(set) var elapsed: Double = 0
    public internal(set) var running = true
    public internal(set) var reasoningStarted: Double?
    public internal(set) var firstResponse: Double?
    public internal(set) var uploadDuration: Double?
    public internal(set) var afterUpload: Double?
    public internal(set) var firstText: Double?
    public internal(set) var status: Int?
    public internal(set) var error: String?
    public internal(set) var code: String?
    public internal(set) var requestID: String?
    public internal(set) var providerMessage: String?
    public internal(set) var input: Int?
    public internal(set) var output: Int?
    public internal(set) var reasoning: Int?
    public internal(set) var total: Int?

    public func rejectedTranscript() -> Self {
        var copy = self
        copy.error = String(localized: "The response arrived but the transcript format or timestamps were invalid.")
        return copy
    }
}

final class RequestProbe: Sendable {
    private let started = ProcessInfo.processInfo.systemUptime
    private let openAI: Bool
    private let credential: String
    private let state: Mutex<ModelRequest>
    private var seconds: Double { max(0, ProcessInfo.processInfo.systemUptime - started) }

    init(provider: ModelProvider, audio: Bool, offset: Int = 0, credential: String = "") {
        self.openAI = provider == .openAI
        self.credential = openAI ? credential : ""
        let clips = ModelRequest.clips
        state = Mutex(ModelRequest(id: UUID(), started: Date(), provider: provider, audio: audio,
                                   clip: clips.indices.contains(offset) ? clips[offset] : nil))
        ModelRequest.observe?(state.withLock { $0 })
    }

    func response(_ status: Int? = nil, requestID: String? = nil) {
        let identifier = openAI ? diagnosticID(requestID) : nil
        let update = state.withLock { value -> ModelRequest? in
            if let status { value.status = status }
            if let identifier { value.requestID = identifier }
            guard value.firstResponse == nil else { return nil }
            value.firstResponse = seconds
            return value
        }
        if let update { ModelRequest.observe?(update) }
    }

    func networkTiming(start: Date?, end: Date?, firstByte: Date?) {
        guard let start, let end, end >= start else { return }
        state.withLock {
            $0.uploadDuration = end.timeIntervalSince(start)
            if let firstByte, firstByte >= end { $0.afterUpload = firstByte.timeIntervalSince(end) }
        }
    }

    func reasoning() {
        let update = state.withLock { value -> ModelRequest? in
            guard value.reasoningStarted == nil && value.firstText == nil else { return nil }
            value.reasoningStarted = seconds
            return value
        }
        if let update { ModelRequest.observe?(update) }
    }

    func answering() {
        let update = state.withLock { value -> ModelRequest? in
            guard value.firstText == nil else { return nil }
            value.firstText = seconds
            return value
        }
        if let update { ModelRequest.observe?(update) }
    }

    func issue(_ reason: String, code: String? = nil) {
        state.withLock {
            $0.error = reason
            if !openAI, let code, Self.safeCodes.contains(code) { $0.code = code }
        }
    }

    /// Handles flat stream errors and nested response.error or HTTP error
    /// envelopes. A response ID, event ID or local UUID is not a request ID.
    func openAIError(_ envelope: [String: Any]) {
        guard openAI else { return }
        let response = envelope["response"] as? [String: Any]
        let error = (response?["error"] as? [String: Any]) ?? (envelope["error"] as? [String: Any])
        let code = diagnosticID(error?["code"] as? String ?? envelope["code"] as? String)
        let requestID = diagnosticID(error?["request_id"] as? String ?? response?["request_id"] as? String
            ?? envelope["request_id"] as? String)
        let message = error?["message"] as? String ?? envelope["message"] as? String ?? envelope["error"] as? String
        let safe = message.flatMap(sanitized)
        state.withLock {
            if let code { $0.code = code }
            if let safe { $0.providerMessage = safe }
            if $0.requestID == nil { $0.requestID = requestID }
        }
    }

    private func diagnosticID(_ value: String?) -> String? {
        guard let value, (1...192).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 58, 95].contains($0) }),
              value.range(of: Self.sensitivePrefix, options: .regularExpression) == nil,
              credential.isEmpty || !value.contains(credential) else { return nil }
        return value
    }

    private static let sensitivePrefix = #"(?i)(?<![a-z0-9])(?:sk-|sess-|org-|proj_)"#

    private func sanitized(_ source: String) -> String? {
        let mask = "[redacted]"
        // Avoid retaining a partially cut credential or inline audio payload.
        guard source.utf8.count <= 32_768 else { return mask }
        var text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !credential.isEmpty { text = text.replacingOccurrences(of: credential, with: mask) }
        for pattern in [
            #"(?i)\b(?:bearer|basic)\s+[^\s,;]+"#,
            Self.sensitivePrefix + #"[a-z0-9_.*\-]+"#,
            #"(?i)\b(?:api[_ -]?key|access[_ -]?token|authorization|password|secret)["']?\s*[:=]\s*["']?[^\s,;}"']+"#,
            #"(?i)\b(?:https?://|data:)[^\s"']+"#,
            #"(?i)\b[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}\b"#,
            #"[A-Za-z0-9_+/=-]{80,}"#,
            #"(?i)\b(?:prompt|transcript|input_text|audio_url|instructions|input|input_audio|messages|content|text|audio)["']?\s*[:=]\s*[\s\S]*"#,
            #"[\x00-\x08\x0B-\x1F\x7F\u202A-\u202E\u2066-\u2069]"#,
        ] {
            text = text.replacingOccurrences(of: pattern, with: mask, options: .regularExpression)
        }
        return text.count > 2_048 ? String(text.prefix(2_048)) + "…" : text
    }

    static let safeCodes: Set<String> = [
        "server_error", "invalid_request_error", "rate_limit_exceeded", "insufficient_quota", "credit_balance_exhausted",
        "context_length_exceeded", "max_output_tokens", "audio_too_long", "audio_too_large", "audio_duration_exceeded",
        "invalid_audio", "invalid_api_key", "model_not_found", "content_filter", "overloaded", "service_unavailable",
        "request_timeout", "invalid_value", "unsupported_value", "unsupported_parameter", "content_policy_violation",
    ]

    func usage(_ value: Any?) {
        guard let info = value as? [String: Any] else { return }
        func count(_ dictionary: [String: Any], _ keys: [String]) -> Int? {
            for key in keys {
                if let n = dictionary[key] as? Int, n >= 0, n <= 1_000_000_000 { return n }
            }
            return nil
        }
        let details = (info["output_tokens_details"] ?? info["completion_tokens_details"]) as? [String: Any] ?? info
        state.withLock {
            $0.input = count(info, ["input_tokens", "prompt_tokens", "inputTokens", "prompt_eval_count"]) ?? $0.input
            $0.output = count(info, ["output_tokens", "completion_tokens", "outputTokens", "eval_count"]) ?? $0.output
            $0.reasoning = count(details, ["reasoning_tokens", "reasoningOutputTokens"]) ?? $0.reasoning
            $0.total = count(info, ["total_tokens", "totalTokens"]) ?? $0.total
        }
    }

    func finish(_ failure: Error? = nil) {
        let receipt = state.withLock { value in
            value.elapsed = seconds
            value.running = false
            if value.total == nil, let input = value.input, let output = value.output { value.total = input + output }
            if let failure, value.error == nil {
                if failure is CancellationError { value.error = String(localized: "Cancelled") }
                else { value.error = ((failure as? ModelError) ?? .network).localizedDescription }
            }
            return value
        }
        ModelRequest.observe?(receipt)
    }
}
