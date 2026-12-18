import Foundation
import Synchronization

/// A content-free receipt. Only locally defined reasons and recognized error
/// codes are retained. Never persist prompts, provider messages or headers.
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
    public internal(set) var firstText: Double?
    public internal(set) var status: Int?
    public internal(set) var error: String?
    public internal(set) var code: String?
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
    private let state: Mutex<ModelRequest>
    private var seconds: Double { max(0, ProcessInfo.processInfo.systemUptime - started) }

    init(provider: ModelProvider, audio: Bool, offset: Int = 0) {
        let clips = ModelRequest.clips
        state = Mutex(ModelRequest(id: UUID(), started: Date(), provider: provider, audio: audio,
                                   clip: clips.indices.contains(offset) ? clips[offset] : nil))
        ModelRequest.observe?(state.withLock { $0 })
    }

    func response(_ status: Int? = nil) {
        let update = state.withLock { value -> ModelRequest? in
            if let status { value.status = status }
            guard value.firstResponse == nil else { return nil }
            value.firstResponse = seconds
            return value
        }
        if let update { ModelRequest.observe?(update) }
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
            if let code, Self.safeCodes.contains(code) { $0.code = code }
        }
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
