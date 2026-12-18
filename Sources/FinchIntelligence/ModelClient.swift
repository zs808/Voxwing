import Foundation
import FoundationModels

public enum ModelProvider: String, Codable, CaseIterable, Sendable {
    case apple, ollama, localCompatible, codex, openAI, openRouter, compatible

    /// Local server modes pin requests to loopback. The server itself must be trusted to run on-device.
    public var isLocal: Bool { self == .apple || self == .ollama || self == .localCompatible }
    public var hasSpeechAPI: Bool { [.openAI, .openRouter, .compatible, .localCompatible].contains(self) }
}

public enum ModelAPI: String, Codable, CaseIterable, Sendable {
    case chatCompletions, responses
}

/// A transient request configuration. Persist the provider's key separately in Keychain.
public struct ModelConfiguration: Sendable, CustomStringConvertible {
    public static func validateEndpoint(_ address: String, local: Bool) throws {
        _ = try HTTPProvider.endpoint(address, local: local)
    }

    public let provider: ModelProvider
    public let model: String
    public let api: ModelAPI
    public let baseURL: String
    public let codexPath: String
    public let timeout: TimeInterval
    public let speech: SpeechAPI?
    /// Optional catalog metadata. Nil means the provider did not advertise its modalities.
    public let supportsAudio: Bool?
    public let contextWindow: Int?
    public let maxAudioSeconds: Int?
    public let maxOutputTokens: Int?
    public var usesInlineAudio: Bool { speech == nil && (provider == .openAI || provider == .codex) }
    public var audioByteLimit: Int { AudioClip.byteLimit(inline: usesInlineAudio) }
    public static func isAstra(_ model: String) -> Bool {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return name == "gpt-6.3-astra" || name.hasPrefix("gpt-6.3-astra-")
    }

    /// Astra is a Responses model even when selected in the optional
    /// transcription field. Keep the main model and its limits for recaps.
    public var transcriber: Self {
        guard provider == .openAI, let speech, Self.isAstra(speech.model) else { return self }
        let same = model == speech.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(provider: provider, model: speech.model, apiKey: apiKey, timeout: timeout,
                    supportsAudio: same ? supportsAudio : true, contextWindow: same ? contextWindow : nil,
                    maxAudioSeconds: same ? maxAudioSeconds : nil, maxOutputTokens: same ? maxOutputTokens : nil)
    }
    let apiKey: String
    public var hasKey: Bool { !apiKey.isEmpty }
    public var supportsVoiceReferences: Bool {
        (provider == .codex || provider == .openAI) && supportsAudio != false && speech == nil
    }

    public init(
        provider: ModelProvider, model: String = "", api: ModelAPI = .chatCompletions,
        baseURL: String = "", apiKey: String = "", codexPath: String = "", timeout: TimeInterval = 180,
        speech: SpeechAPI? = nil, supportsAudio: Bool? = nil, contextWindow: Int? = nil,
        maxAudioSeconds: Int? = nil, maxOutputTokens: Int? = nil
    ) {
        self.provider = provider
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.api = provider == .openAI ? .responses : api
        self.maxAudioSeconds = maxAudioSeconds
        self.maxOutputTokens = maxOutputTokens
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.codexPath = codexPath.trimmingCharacters(in: .whitespacesAndNewlines)
        self.timeout = timeout
        self.speech = speech
        self.supportsAudio = supportsAudio
        if let contextWindow, contextWindow > 0 {
            self.contextWindow = contextWindow
        } else if provider == .apple {
            #if compiler(>=6.3)
            self.contextWindow = SystemLanguageModel.default.contextSize
            #else
            self.contextWindow = 4096
            #endif
        } else {
            self.contextWindow = nil
        }
    }

    public var description: String { "ModelConfiguration(\(provider.rawValue))" }
}

public struct ModelDescriptor: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    /// nil when a provider's catalog does not say which input modalities a model accepts.
    public let supportsAudio: Bool?
    public let contextWindow: Int?

    public let maxAudioSeconds: Int?
    public let maxOutputTokens: Int?

    public init(id: String, name: String, supportsAudio: Bool?, contextWindow: Int? = nil,
                maxAudioSeconds: Int? = nil, maxOutputTokens: Int? = nil) {
        self.id = id
        self.name = name
        self.supportsAudio = supportsAudio
        self.contextWindow = contextWindow
        self.maxAudioSeconds = maxAudioSeconds
        self.maxOutputTokens = maxOutputTokens
    }

    init(id: String, name: String, supportsAudio: Bool?, entry: [String: Any]) {
        func positive(_ keys: [String]) -> Int? {
            keys.compactMap { entry[$0] as? Int }.first { $0 > 1 }
        }
        self.init(id: id, name: name, supportsAudio: supportsAudio, contextWindow: Self.window(in: entry),
                  maxAudioSeconds: positive(["max_audio_duration_seconds", "maxAudioDurationSeconds", "max_audio_seconds"]),
                  maxOutputTokens: positive(["max_output_tokens", "maxOutputTokens", "max_completion_tokens"]))
    }

    /// Use the advertised window, not a larger optional maximum or an output limit.
    static func window(in entry: [String: Any]) -> Int? {
        for key in ["contextWindow", "context_window", "context_length", "contextLength", "num_ctx"] {
            if let value = entry[key] as? Int, value > 1 { return value }
        }
        return nil
    }
}

/// Safe to display. Never forward provider payloads, subprocess output, local paths or keys.
public enum ModelError: Error, LocalizedError, Equatable {
    case audioDuration, clipCompression, outputLimit
    case appleUnavailable, appleFailed, codexUnavailable, codexSignature, codexIsolation, codexLogin, codexFailed, codexModel
    case missingModel, invalidKey, invalidEndpoint, audioUnsupported, invalidAudio, audioTooLarge, apiBalance
    case invalidLocalEndpoint, localModelUnavailable, localServerUnavailable, ollamaAudio
    case network, http(Int), serviceUnavailable, timedOut, invalidResponse, incomplete, refused, noText, contextExceeded

    public var errorDescription: String? {
        switch self {
        case .appleUnavailable: String(localized: "Apple Intelligence is unavailable. Check its settings and model download.")
        case .appleFailed: String(localized: "Apple Intelligence could not complete this request.")
        case .codexUnavailable: String(localized: "Install the Codex CLI or choose its executable in Settings.")
        case .codexSignature: String(localized: "Choose an official Codex executable signed by OpenAI.")
        case .codexIsolation: String(localized: "Codex could not start an isolated session. Update the CLI or choose another provider.")
        case .codexLogin: String(localized: "Sign in to the Codex CLI with ChatGPT, then try again.")
        case .codexModel: String(localized: "The signed-in Codex CLI did not list this model. Refresh the model list and choose a model.")
        case .audioDuration: String(localized: "This model rejected the audio duration. Choose a shorter clip in Intelligence.")
        case .clipCompression: String(localized: "Could not compress a long clip. Check LAME or choose 5 minutes in Intelligence.")
        case .codexFailed: String(localized: "Codex could not complete this request. Check the CLI version, model ID and usage limits.")
        case .missingModel: String(localized: "Select a model or enter a model ID.")
        case .invalidKey: String(localized: "Enter a valid API key for this provider.")
        case .apiBalance: String(localized: "Check the OpenAI API balance and spending limits for the organization that issued this key.")
        case .invalidEndpoint: String(localized: "Use an HTTPS API root without credentials, query or fragment. HTTP is allowed on loopback only.")
        case .invalidLocalEndpoint: String(localized: "Use a local server URL with 127.0.0.1, [::1] or localhost and no credentials, query or fragment.")
        case .localModelUnavailable: String(localized: "Choose an installed local chat model. Remote models cannot process local meetings.")
        case .localServerUnavailable: String(localized: "Start the local model server and check its URL and port.")
        case .ollamaAudio: String(localized: "Use a WAV clip for Ollama audio input.")
        case .audioUnsupported: String(localized: "This model needs a text transcript. Choose an audio model to send a recording.")
        case .invalidAudio: String(localized: "Use a readable WAV or MP3 clip.")
        case .audioTooLarge: String(localized: "The recording exceeds the upload limit. Choose a shorter clip.")
        case .outputLimit: String(localized: "The model reached its output limit. Try a shorter selection.")
        case .network: String(localized: "Could not connect to the model provider. Check the endpoint and network connection.")
        case .serviceUnavailable: String(localized: "The provider reported a server error. Try again later.")
        case .http(300...399): String(localized: "The endpoint redirected the request. Enter the final API root directly.")
        case .http(401), .http(403): String(localized: "The provider denied access. Check your API key and model access.")
        case .http(404): String(localized: "The provider could not find this endpoint or model. Check the API type and model ID.")
        case .http(413): String(localized: "The provider rejected the request size. Try a shorter clip.")
        case .http(429): String(localized: "The provider's rate or usage limit was reached. Try again later.")
        case .http(let code): String(format: String(localized: "The provider rejected the request (HTTP %@). Check the model, API type and input format."), "\(code)")
        case .timedOut: String(localized: "The model request timed out. Try again with a shorter input.")
        case .invalidResponse: String(localized: "The model provider returned an invalid response.")
        case .incomplete: String(localized: "The model stopped before completing the request.")
        case .refused: String(localized: "The model declined this request.")
        case .noText: String(localized: "The model returned no text.")
        case .contextExceeded: String(localized: "The input exceeds the model's context window. Try a shorter selection.")
        }
    }
}

public struct ModelClient: Sendable {
    public static let codexSessionLimit = 5
    /// Request lifecycle only. No model content is sent to the progress observer.
    public enum RequestPhase: Int, Sendable { case connecting, waiting, reasoning, answering }
    public typealias PhaseHandler = @Sendable (RequestPhase) -> Void
    public typealias AnswerDelta = @Sendable (String) -> Void
    typealias SendRequest = @Sendable (URLRequest) async throws -> (Data, Int)

    let configuration: ModelConfiguration
    private var textModel: ModelDescriptor?
    public var textContextWindow: Int? { textModel?.contextWindow ?? configuration.contextWindow }
    typealias Transport = @Sendable (URLRequest, PhaseHandler?, AnswerDelta?) async throws -> (Data, Int)
    let sendRequest: Transport

    public init(configuration: ModelConfiguration) {
        self.configuration = configuration
        self.sendRequest = HTTPProvider.send
    }

    init(configuration: ModelConfiguration, sendRequest: @escaping SendRequest) {
        self.configuration = configuration
        self.sendRequest = { request, _, _ in try await sendRequest(request) }
    }

    public static var appleAvailable: Bool { SystemLanguageModel.default.isAvailable }
    public static var codexPath: String? { CodexProvider.executablePath }

    /// Resolve the catalog once for a text recap, including manually entered
    /// models. Only this returned copy can reuse the descriptor across parts.
    public func preparingTextRecap() async throws -> Self {
        guard configuration.provider == .codex else { return self }
        var prepared = self
        prepared.textModel = try await requesting {
            try await CodexProvider(configuration: configuration).selectModel(audio: false)
        }
        return prepared
    }

    public typealias PairDelta = @Sendable (Int, String) -> Void
    public typealias PairAnswer = @Sendable (Int, String) throws -> Void

    private static func referenceClips(_ references: [Data]) throws -> [AudioClip] {
        try references.map { data in
            guard (1000...32_000).contains(data.count),
                  data.starts(with: "ID3".utf8) || (data[0] == 0xff && data[1] & 0xe0 == 0xe0)
            else { throw ModelError.invalidAudio }
            return AudioClip(format: "mp3", data: data)
        }
    }

    public func consecutive(instructions: String, initial: String, continuation: String,
                            first: URL, second: URL, references: [Data],
                            delta: @escaping PairDelta, finish: @escaping PairAnswer) async throws {
        guard configuration.provider == .codex, configuration.speech == nil, configuration.supportsAudio != false,
              references.count <= 6 else { throw ModelError.audioUnsupported }
        try await requesting(turns: 2) {
            guard let a = try AudioClip.load(first, inline: true), let b = try AudioClip.load(second, inline: true)
            else { throw ModelError.invalidAudio }
            try await CodexProvider(configuration: configuration).consecutive(
                instructions: instructions, initial: initial, continuation: continuation, first: a, second: b,
                references: try Self.referenceClips(references), delta: delta, finish: finish)
        }
    }

    public func generate(instructions: String, input: String, audioURL: URL? = nil, references: [Data] = [],
                         onDelta: AnswerDelta? = nil, onPhase: PhaseHandler? = nil) async throws -> String {
        try await requesting(audio: audioURL != nil) {
            onPhase?(.connecting)
            guard audioURL == nil || configuration.supportsAudio != false else { throw ModelError.audioUnsupported }
            guard references.isEmpty || (configuration.supportsVoiceReferences
                && audioURL != nil && references.count <= 6) else { throw ModelError.audioUnsupported }
            let result: String
            switch configuration.provider {
            case .apple:
                guard audioURL == nil else { throw ModelError.audioUnsupported }
                guard Self.appleAvailable else { throw ModelError.appleUnavailable }
                let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
                do {
                    result = try await session.respond(to: input).content
                } catch {
                    try Task.checkCancellation()
                    #if compiler(>=6.4)
                    if #available(macOS 27, *), let failure = error as? LanguageModelError {
                        switch failure {
                        case .contextSizeExceeded: throw ModelError.contextExceeded
                        case .refusal, .guardrailViolation: throw ModelError.refused
                        default: break
                        }
                    }
                    #endif
                    if let failure = error as? LanguageModelSession.GenerationError {
                        switch failure {
                        case .exceededContextWindowSize: throw ModelError.contextExceeded
                        case .refusal, .guardrailViolation: throw ModelError.refused
                        default: break
                        }
                    }
                    throw ModelError.appleFailed
                }
            case .codex:
                result = try await CodexProvider(configuration: configuration).generate(
                    instructions: instructions, input: input, audio: try AudioClip.load(audioURL, inline: true),
                    references: try Self.referenceClips(references), preparedTextModel: textModel,
                    onPhase: onPhase, onDelta: onDelta
                )
            case .openAI, .openRouter, .compatible, .ollama, .localCompatible:
                result = try await HTTPProvider(configuration: configuration, sendRequest: sendRequest)
                    .generate(instructions: instructions, input: input, audioURL: audioURL,
                              references: try Self.referenceClips(references), onPhase: onPhase, onDelta: onDelta)
            }
            let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ModelError.noText }
            return text
        }
    }

    public func models() async throws -> [ModelDescriptor] {
        try await requesting {
            switch configuration.provider {
            case .apple:
                guard Self.appleAvailable else { throw ModelError.appleUnavailable }
                return [ModelDescriptor(id: "apple", name: String(localized: "Apple Intelligence"), supportsAudio: false)]
            case .codex:
                return try await CodexProvider(configuration: configuration).models()
            case .openAI, .openRouter, .compatible, .ollama, .localCompatible:
                return try await HTTPProvider(configuration: configuration, sendRequest: sendRequest).models()
            }
        }
    }

    func requesting<T: Sendable>(turns: Int = 1, audio: Bool? = nil,
                                 _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let execute: @Sendable () async throws -> T = {
            // Do not time the queue or catalog reads. Codex measures each turn separately.
            guard let audio, ModelRequest.observe != nil, configuration.provider != .codex else {
                return try await timedRequest(operation, turns: turns)
            }
            let probe = RequestProbe(provider: configuration.provider, audio: audio, credential: configuration.apiKey)
            do {
                let result = try await ModelRequest.$current.withValue(probe) {
                    try await timedRequest(operation, turns: turns)
                }
                probe.finish()
                return result
            } catch {
                probe.finish(error)
                throw error
            }
        }
        if configuration.provider == .codex || configuration.provider == .openAI {
            return try await CodexSessionPool.shared.withSlot(execute)
        }
        return try await execute()
    }

    private func timedRequest<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T, turns: Int = 1) async throws -> T {
        try Task.checkCancellation()
        let timeout = configuration.timeout * Double(turns)
        guard timeout.isFinite, timeout > 0, timeout < Double(UInt64.max / 1_000_000_000) else {
            throw ModelError.timedOut
        }
        do {
            return try await withThrowingTaskGroup(of: T.self) { group in
                defer { group.cancelAll() }
                group.addTask(operation: operation)
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw ModelError.timedOut
                }
                guard let result = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return result
            }
        } catch {
            try Task.checkCancellation()
            if let error = error as? ModelError { throw error }
            if error is CancellationError { throw CancellationError() }
            if let error = error as? URLError {
                if error.code == .timedOut { throw ModelError.timedOut }
                if error.code == .cancelled { throw CancellationError() }
                if configuration.provider.isLocal { throw ModelError.localServerUnavailable }
            }
            throw ModelError.network
        }
    }
}
