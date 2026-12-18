import Foundation

extension HTTPProvider {
    /// Ollama accepts both explicit :cloud sources and legacy :tag-cloud names, including aliases.
    static func isCloudAlias(_ id: String) -> Bool {
        id.lowercased().split(separator: ":").dropFirst().contains {
            let tag = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return tag == "cloud" || tag.hasSuffix("-cloud")
        }
    }

    static func isRemote(_ entry: [String: Any]) -> Bool {
        ["remote_host", "remote_model"].contains { key in
            guard let field = entry[key], !(field is NSNull) else { return false }
            return (field as? String)?.isEmpty != true
        }
    }

    func ollamaModels() async throws -> [ModelDescriptor] {
        var catalog: [ModelDescriptor] = []
        for model in try await installedModels() {
            var capabilities = model.capabilities
            if capabilities == nil {
                do { capabilities = try await localCapabilities(id: model.id) }
                catch ModelError.http(404) { continue }
            }
            guard let capabilities, capabilities.contains("completion") else { continue }
            catalog.append(ModelDescriptor(id: model.id, name: model.id, supportsAudio: capabilities.contains("audio"),
                                           contextWindow: model.window))
        }
        return catalog.sorted { $0.id < $1.id }
    }

    func generateOllama(instructions: String, input: String, audioURL: URL?) async throws -> String {
        let model = configuration.model
        let requested = model.hasSuffix(":local") ? String(model.dropLast(6)) : model
        let installed = try await installedModels()
        guard let id = installed.first(where: { $0.id == requested || $0.id == requested + ":latest" })?.id,
              let capabilities = try await localCapabilities(id: id), capabilities.contains("completion") else {
            throw ModelError.localModelUnavailable
        }
        var user: [String: Any] = ["role": "user", "content": input]
        if let audioURL {
            guard capabilities.contains("audio") else { throw ModelError.audioUnsupported }
            guard audioURL.pathExtension.lowercased() == "wav", let audio = try AudioClip.load(audioURL) else {
                throw ModelError.ollamaAudio
            }
            // Ollama v0.40.22 maps input_audio to api.Message.Images, whose bytes are sniffed
            // by llm.NewMediaData. The native API uses this field for both audio and images.
            user["images"] = [audio.base64]
        }
        let messages: [[String: Any]] = [["role": "system", "content": instructions], user]
        // Force local resolution again at generation time, even if a tag changed since discovery.
        let answer = try await ollamaRequest("api/chat", [
            "model": id + ":local", "stream": false, "truncate": false, "shift": false, "messages": messages,
        ])
        guard !Self.isRemote(answer) else { throw ModelError.localModelUnavailable }
        guard answer["done"] as? Bool == true else { throw ModelError.incomplete }
        if let reason = answer["done_reason"] as? String, reason != "stop" {
            throw reason == "length" ? ModelError.outputLimit : .incomplete
        }
        guard let message = answer["message"] as? [String: Any],
              let text = message["content"] as? String else { throw ModelError.invalidResponse }
        return text
    }

    private func installedModels() async throws -> [(id: String, capabilities: [String]?, window: Int?)] {
        let response = try await perform(request(path: "api/tags"))
        guard let models = response["models"] as? [[String: Any]] else { throw ModelError.invalidResponse }
        var seen = Set<String>()
        return models.compactMap { model in
            guard !Self.isRemote(model), let id = (model["model"] ?? model["name"]) as? String,
                  !id.isEmpty, !Self.isCloudAlias(id), !Self.isCloudAlias(model["name"] as? String ?? ""),
                  (model["size"] as? Int ?? 0) > 0, (model["digest"] as? String)?.isEmpty == false,
                  seen.insert(id).inserted else { return nil }
            return (id, model["capabilities"] as? [String], ModelDescriptor.window(in: model))
        }
    }

    private func localCapabilities(id: String) async throws -> [String]? {
        let detail = try await ollamaRequest("api/show", ["model": id + ":local"])
        guard !Self.isRemote(detail) else { return nil }
        return detail["capabilities"] as? [String]
    }

    private func ollamaRequest(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var request = try request(path: path)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        return try await perform(request)
    }
}
