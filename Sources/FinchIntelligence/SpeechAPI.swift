import Foundation

/// A provider may expose a dedicated speech endpoint alongside its chat model.
/// A missing override always uses the normal multimodal request path.
public struct SpeechAPI: Codable, Equatable, Sendable {
    public enum Output: String, Codable, Sendable, CaseIterable {
        case text, timed, speakers
    }
    public var model: String
    public var output: Output

    public init(model: String, output: Output = .text) {
        self.model = model
        self.output = output
    }
}

public struct SpeechResponse: Sendable {
    public struct Segment: Decodable, Sendable {
        public let speaker: String?
        public let start: Double
        public let end: Double
        public let text: String

        private enum CodingKeys: String, CodingKey { case start, end, speaker, text, word }
        public init(from decoder: Decoder) throws {
            let item = try decoder.container(keyedBy: CodingKeys.self)
            start = try item.decode(Double.self, forKey: .start)
            end = try item.decode(Double.self, forKey: .end)
            guard start >= 0, end > start else { throw ModelError.invalidResponse }
            text = try item.decodeIfPresent(String.self, forKey: .text) ?? item.decode(String.self, forKey: .word)
            if let number = try? item.decode(Int.self, forKey: .speaker) { speaker = String(number) }
            else { speaker = try item.decodeIfPresent(String.self, forKey: .speaker) }
        }
    }

    public let text: String
    public let words: Bool
    public let wordTimings: [Segment]
    public let segments: [Segment]

    init(_ body: [String: Any]) throws {
        func parts(_ key: String) throws -> [Segment] {
            guard let raw = body[key], !(raw is NSNull) else { return [] }
            guard let items = raw as? [[String: Any]], items.count <= 5_000,
                  let data = try? JSONSerialization.data(withJSONObject: items),
                  let result = try? JSONDecoder().decode([Segment].self, from: data) else {
                throw ModelError.invalidResponse
            }
            return result
        }
        let phrases = try parts("segments")
        let tokens = try parts("words")
        // Keep sentence text as the default. Only substitute matching words for local attribution.
        func joinedText(_ parts: [Segment]) -> String {
            parts.map(\.text).joined().filter { !$0.isWhitespace }
        }
        wordTimings = !tokens.isEmpty && !phrases.contains { $0.speaker != nil }
            && joinedText(tokens) == joinedText(phrases) ? tokens : []
        words = !tokens.isEmpty && (phrases.isEmpty ||
            (!phrases.contains { $0.speaker != nil } && tokens.contains { $0.speaker != nil }))
        segments = words ? tokens : phrases
        guard body["text"] is String || !segments.isEmpty else { throw ModelError.invalidResponse }
        text = body["text"] as? String ?? ""
    }
}

extension ModelClient {
    public func speechModels() async throws -> [ModelDescriptor] {
        guard configuration.provider.hasSpeechAPI else { throw ModelError.audioUnsupported }
        return try await requesting {
            try await HTTPProvider(configuration: configuration, sendRequest: sendRequest).models(speech: true)
        }
    }

    public func transcribe(_ file: URL) async throws -> SpeechResponse {
        guard configuration.provider.hasSpeechAPI, let speech = configuration.speech else { throw ModelError.audioUnsupported }
        return try await requesting(audio: true) {
            let http = HTTPProvider(configuration: configuration, sendRequest: sendRequest)
            return try await http.transcribe(file, options: speech)
        }
    }
}

extension HTTPProvider {
    func transcribe(_ file: URL, options: SpeechAPI) async throws -> SpeechResponse {
        let model = options.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.utf8.count <= 512,
              model.rangeOfCharacter(from: .controlCharacters) == nil else { throw ModelError.missingModel }
        if configuration.provider == .localCompatible {
            guard !Self.isCloudAlias(model) else { throw ModelError.localModelUnavailable }
            try await rejectAdvertisedRemoteModel(model)
        }
        var upload = try request(path: "audio/transcriptions")
        upload.httpMethod = "POST"
        guard let clip = try AudioClip.load(file) else { throw ModelError.invalidAudio }
        if configuration.provider == .openRouter {
            var json: [String: Any] = [
                "model": model,
                "input_audio": ["format": clip.format, "data": clip.base64],
                "provider": ["data_collection": "deny"],
            ]
            if options.output != .text { json["response_format"] = "verbose_json" }
            if options.output == .speakers { json["diarize"] = true }
            upload.setValue("application/json", forHTTPHeaderField: "Content-Type")
            upload.httpBody = try JSONSerialization.data(withJSONObject: json, options: .withoutEscapingSlashes)
        } else {
            let boundary = "Voxwing-" + UUID().uuidString
            var data = Data()
            func field(_ name: String, _ value: String) {
                data.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
            }
            field("model", model)
            switch options.output {
            case .text: break
            case .timed: field("response_format", "verbose_json")
            case .speakers:
                field("response_format", "diarized_json")
                field("chunking_strategy", "auto")
            }
            data.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.\(clip.format)\"\r\n".utf8)
            let mime = clip.format == "wav" ? "audio/wav" : "audio/mpeg"
            data.append(contentsOf: "Content-Type: \(mime)\r\n\r\n".utf8)
            data.append(clip.data)
            data.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            upload.httpBody = data
        }
        let body = try await perform(upload)
        return try SpeechResponse(body)
    }
}
