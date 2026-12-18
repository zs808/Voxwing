import Foundation

struct HTTPProvider {
    let configuration: ModelConfiguration
    let sendRequest: ModelClient.Transport

    func generate(instructions: String, input: String, audioURL: URL?, references: [AudioClip] = [],
                  onPhase: ModelClient.PhaseHandler? = nil,
                  onDelta: ModelClient.AnswerDelta?) async throws -> String {
        guard !configuration.model.isEmpty else { throw ModelError.missingModel }
        if configuration.provider.isLocal, Self.isCloudAlias(configuration.model) { throw ModelError.localModelUnavailable }
        if configuration.provider == .ollama {
            return try await generateOllama(instructions: instructions, input: input, audioURL: audioURL)
        }
        if configuration.provider == .localCompatible { try await rejectAdvertisedRemoteModel(configuration.model) }
        let responses = configuration.api == .responses
        var request = try request(path: responses ? "responses" : "chat/completions")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let audio = try AudioClip.load(audioURL, inline: configuration.usesInlineAudio)
        var body: [String: Any] = ["model": configuration.model]
        let streaming = configuration.provider == .openAI
        if streaming {
            body["stream"] = true
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        if configuration.model == "gpt-6.3-astra", configuration.provider == .openAI {
            body["reasoning"] = ["effort": "xhigh"]
        } else if configuration.model == "openai/gpt-6.3-astra", configuration.provider == .openRouter {
            body["reasoning"] = ["effort": "xhigh"]
        }
        if responses {
            var parts = [["type": "input_text", "text": input]]
            if let audio {
                // R1…Rn follow the contact order. Only the last recording is transcribed.
                for clip in references + [audio] {
                    parts.append(["type": "input_audio", "audio_url": clip.dataURL])
                }
            }
            body["instructions"] = instructions
            body["input"] = [["role": "user", "content": parts]] as [[String: Any]]
            body["store"] = false
        } else {
            var content: Any = input
            if let audio {
                var parts: [[String: Any]] = [["type": "text", "text": input]]
                for clip in references + [audio] {
                    parts.append(["type": "input_audio", "input_audio": ["format": clip.format, "data": clip.base64]])
                }
                content = parts
            }
            body["messages"] = [
                ["role": "system", "content": instructions],
                ["role": "user", "content": content],
            ] as [[String: Any]]
        }
        if configuration.provider == .openRouter { body["provider"] = ["data_collection": "deny"] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        let response = try await perform(request, onPhase: streaming ? onPhase : nil, onDelta: streaming ? onDelta : nil)
        return responses ? try responseText(response) : try chatText(response)
    }

    /// The catalog can change between discovery and a manual or automatic request.
    /// A loopback service without a catalog is still an explicit trust decision.
    func rejectAdvertisedRemoteModel(_ model: String) async throws {
        do {
            let response = try await perform(request(path: "models"))
            guard let entries = response["data"] as? [[String: Any]] else { throw ModelError.invalidResponse }
            let id = model.lowercased()
            let aliases = Set([id, id + ":latest", id.hasSuffix(":latest") ? String(id.dropLast(7)) : id])
            for entry in entries {
                let names = ["id", "model", "name"].compactMap { (entry[$0] as? String)?.lowercased() }
                if names.contains(where: aliases.contains), Self.isRemote(entry) || names.contains(where: Self.isCloudAlias) {
                    throw ModelError.localModelUnavailable
                }
            }
        } catch ModelError.http(let status) where [404, 405, 501].contains(status) {
            return
        }
    }

    func models(speech: Bool = false) async throws -> [ModelDescriptor] {
        if configuration.provider == .ollama { return try await ollamaModels() }
        let dedicated = speech && configuration.provider == .openRouter
        let response = try await perform(request(path: dedicated ? "audio/transcriptions/models" : "models"))
        guard let entries = response["data"] as? [[String: Any]] else { throw ModelError.invalidResponse }
        var seen = Set<String>()
        return entries.compactMap { entry -> ModelDescriptor? in
            guard let id = entry["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            if configuration.provider.isLocal, Self.isCloudAlias(id) || Self.isRemote(entry) { return nil }
            let architecture = entry["architecture"] as? [String: Any]
            let output = (architecture?["output_modalities"] ?? entry["output_modalities"]) as? [String]
            if let output, !output.contains("text") && !(speech && output.contains("transcription")) { return nil }
            let input = (architecture?["input_modalities"] ?? entry["input_modalities"]) as? [String]
            let audio = dedicated ? true : input?.contains("audio") ?? knownAudioSupport(id)
            return ModelDescriptor(id: id, name: entry["name"] as? String ?? id, supportsAudio: audio,
                                   entry: entry)
        }.sorted { $0.id < $1.id }
    }

    // The OpenAI /models list traditionally omits modalities. Never infer a negative from a missing field.
    private func knownAudioSupport(_ id: String) -> Bool? {
        guard configuration.provider == .openAI else { return nil }
        return ModelConfiguration.isAstra(id) ? true : nil
    }

    func request(path: String) throws -> URLRequest {
        let root: String
        switch configuration.provider {
        case .openAI: root = "https://api.openai.com/v1"
        case .openRouter: root = "https://openrouter.ai/api/v1"
        case .ollama: root = configuration.baseURL.isEmpty ? "http://127.0.0.1:11434" : configuration.baseURL
        case .compatible, .localCompatible: root = configuration.baseURL
        default: throw ModelError.invalidEndpoint
        }
        let url = try Self.endpoint(root, local: configuration.provider.isLocal)
        var request = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: configuration.timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if configuration.provider == .ollama || (configuration.provider == .openRouter &&
            ["models", "audio/transcriptions/models"].contains(path)) {
            return request
        }
        let key = configuration.apiKey
        if !key.isEmpty {
            guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ModelError.invalidKey }
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        } else if configuration.provider != .compatible && configuration.provider != .localCompatible {
            throw ModelError.invalidKey
        }
        return request
    }

    private static let loopback = ["127.0.0.1", "localhost", "::1", "[::1]"]

    static func endpoint(_ root: String, local: Bool) throws -> URL {
        let error = local ? ModelError.invalidLocalEndpoint : ModelError.invalidEndpoint
        guard var parts = URLComponents(string: root, encodingInvalidCharacters: false),
              let host = parts.percentEncodedHost?.lowercased(), !host.isEmpty,
              parts.scheme?.lowercased() == "https" || (parts.scheme?.lowercased() == "http" && loopback.contains(host)),
              parts.rangeOfPort == nil || parts.port != nil,
              (1...65535).contains(parts.port ?? 443),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw error
        }
        if local, !loopback.contains(host) { throw error }
        if local || parts.scheme?.lowercased() == "http" {
            // Avoid name resolution, including a nonstandard hosts-file mapping of localhost.
            parts.host = host.contains(":") ? "[::1]" : "127.0.0.1"
        }
        guard let url = parts.url else { throw error }
        return url
    }

    func perform(_ request: URLRequest, onPhase: ModelClient.PhaseHandler? = nil,
                 onDelta: ModelClient.AnswerDelta? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        let (data, status) = try await sendRequest(request, onPhase, onDelta)
        if request.httpMethod == "POST" { ModelRequest.current?.response(status) }
        guard (200...299).contains(status) else {
            let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let body, request.httpMethod == "POST" { ModelRequest.current?.openAIError(body) }
            if let body, let error = body["error"] as? [String: Any], let code = error["code"] as? String {
                var reason = ModelError.serviceFailure(error)
                // A generic intermediary error must not mask a transport-level
                // rate limit or cause the scheduler to keep sending clips.
                if status == 429 && reason != .apiBalance { reason = .http(429) }
                if status == 401 || status == 403 { reason = .http(status) }
                ModelRequest.current?.issue((reason ?? .http(status)).localizedDescription, code: code)
                if let reason { throw reason }
            }
            if [400, 422].contains(status), let body {
                let error = body["error"] as? [String: Any]
                if let limit = ModelError.audioLimit(error ?? body) { throw limit }
                let message = (error?["message"] as? String ?? body["error"] as? String ?? "").lowercased()
                let param = error?["param"] as? String ?? ""
                let outputOnly = ["max_tokens", "max_output_tokens", "max_completion_tokens", "output length"]
                    .contains { (key: String) in message.hasPrefix(key) || param == key }
                let inputOverflow = (message.contains("input") || message.contains("prompt") || message.contains("messages")) &&
                    message.contains("exceed") && message.contains("context")
                let overWindow = message.contains("maximum context length") && message.contains("you requested")
                if !outputOnly && (error?["code"] as? String == "context_length_exceeded" || inputOverflow || overWindow) {
                    throw ModelError.contextExceeded
                }
            }
            throw ModelError.http(status)
        }
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.invalidResponse
        }
        ModelRequest.current?.usage(body["usage"] ?? body)
        if let error = body["error"], !(error is NSNull) {
            if request.httpMethod == "POST" { ModelRequest.current?.openAIError(body) }
            let details = error as? [String: Any] ?? [:]
            let overContext = details["code"] as? String == "context_length_exceeded"
            let failure = ModelError.serviceFailure(details) ?? ModelError.audioLimit(details)
                ?? (overContext ? .contextExceeded : .invalidResponse)
            ModelRequest.current?.issue(failure.localizedDescription, code: details["code"] as? String)
            throw failure
        }
        return body
    }

    private func chatText(_ body: [String: Any]) throws -> String {
        guard let choices = body["choices"] as? [[String: Any]], let choice = choices.first,
              let message = choice["message"] as? [String: Any] else { throw ModelError.invalidResponse }
        if message["refusal"] is String || choice["finish_reason"] as? String == "content_filter" {
            throw ModelError.refused
        }
        if let reason = choice["finish_reason"] as? String, reason != "stop" {
            throw reason == "length" ? ModelError.outputLimit : .incomplete
        }
        if let text = message["content"] as? String { return text }
        let parts = message["content"] as? [[String: Any]] ?? []
        return parts.filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private func responseText(_ body: [String: Any]) throws -> String {
        if let status = body["status"] as? String, status != "completed" { throw ModelError.incompleteReason(body) }
        guard let output = body["output"] as? [[String: Any]] else {
            guard let text = body["output_text"] as? String else { throw ModelError.invalidResponse }
            return text
        }
        var text: [String] = []
        for item in output where item["type"] as? String == "message" {
            if let role = item["role"] as? String, role != "assistant" { continue }
            if let phase = item["phase"] as? String, phase != "final_answer" { continue }
            if let status = item["status"] as? String, status != "completed" { throw ModelError.incomplete }
            for part in item["content"] as? [[String: Any]] ?? [] {
                if part["type"] as? String == "refusal" { throw ModelError.refused }
                if part["type"] as? String == "output_text", let content = part["text"] as? String {
                    text.append(content)
                }
            }
        }
        return text.joined(separator: "\n")
    }

    static func send(_ request: URLRequest, onPhase: ModelClient.PhaseHandler?,
                     onDelta: ModelClient.AnswerDelta?) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = request.timeoutInterval
        configuration.httpShouldSetCookies = false
        if let host = request.url?.host?.lowercased(), loopback.contains(host) {
            // A non-nil empty dictionary disables system proxies for local connections.
            configuration.connectionProxyDictionary = [:]
        }
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let delegate = NoRedirect()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        onPhase?(.waiting)
        let result: Result<(Data, Int), Error>
        do { result = .success(try await receive(request, session: session, onPhase: onPhase, onDelta: onDelta)) }
        catch { result = .failure(error) }
        // A terminal SSE event can precede EOF. End the transfer before
        // collecting transport metrics, without waiting for a proxy to close.
        session.invalidateAndCancel()
        if let probe = ModelRequest.current, request.httpMethod == "POST", !Task.isCancelled {
            await delegate.reportTiming(to: probe)
        }
        return try result.get()
    }

    private static func receive(_ request: URLRequest, session: URLSession, onPhase: ModelClient.PhaseHandler?,
                                onDelta: ModelClient.AnswerDelta?) async throws -> (Data, Int) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw ModelError.invalidResponse }
        if request.httpMethod == "POST" {
            ModelRequest.current?.response(response.statusCode, requestID: response.value(forHTTPHeaderField: "x-request-id"))
        }
        let errorResponse = [400, 422, 429].contains(response.statusCode) ||
            (request.httpMethod == "POST" && (400...599).contains(response.statusCode))
        guard (200...299).contains(response.statusCode) || errorResponse else {
            return (Data(), response.statusCode)
        }
        let streaming = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
        let limit = errorResponse ? 65_536 : (streaming ? 64 : 8) * 1_024 * 1_024
        if response.expectedContentLength > limit {
            if errorResponse { return (Data(), response.statusCode) }
            throw ModelError.invalidResponse
        }
        if streaming && !errorResponse && response.mimeType == "text/event-stream" {
            return (try await ResponsesStream.read(bytes, limit: limit, onPhase: onPhase,
                                                   onDelta: onDelta ?? { _ in }), response.statusCode)
        }
        if streaming && !errorResponse && response.mimeType != "application/json" {
            ModelRequest.current?.issue(String(localized: "Expected a response stream but received a different content type."))
            throw ModelError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            if data.count >= limit {
                if errorResponse { return (Data(), response.statusCode) }
                throw ModelError.invalidResponse
            }
            data.append(byte)
        }
        if streaming && !errorResponse {
            // Some intermediaries return a single JSON error with status 200.
            // Accept a non-streamed answer only with explicit completion.
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let object, let type = object["type"] as? String, type == "error" || type == "response.failed" {
                throw ResponsesStream.failure(object)
            }
            guard let object, object["error"] is [String: Any] || object["error"] is String ||
                ["completed", "incomplete", "cancelled"].contains(object["status"] as? String ?? "") else {
                ModelRequest.current?.issue(String(localized: "The provider returned JSON without a completed response."))
                throw ModelError.invalidResponse
            }
        }
        return (data, response.statusCode)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    private struct Timing: Sendable {
        let start, end, firstByte: Date?
    }
    private let timing = AsyncStream.makeStream(of: Timing.self, bufferingPolicy: .bufferingNewest(1))

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // Keep dates only. Transactions may also contain credentials and URLs.
        if let t = metrics.transactionMetrics.last(where: { $0.request.httpMethod == "POST" }) {
            timing.continuation.yield(Timing(start: t.requestStartDate, end: t.requestEndDate, firstByte: t.responseStartDate))
        }
        timing.continuation.finish()
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        timing.continuation.finish()
    }

    func reportTiming(to probe: RequestProbe) async {
        // Diagnostics are optional, even if a system callback goes missing.
        await withTaskGroup(of: Timing?.self) { group in
            group.addTask { [stream = timing.stream] in
                for await value in stream { return value }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(100))
                return nil
            }
            defer { group.cancelAll() }
            if let value = await group.next() ?? nil {
                probe.networkTiming(start: value.start, end: value.end, firstByte: value.firstByte)
            }
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
