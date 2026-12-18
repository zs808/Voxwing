import Foundation
import Security

struct CodexProvider {
    let configuration: ModelConfiguration

    static var executablePath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "\(home)/.local/bin/codex", "\(home)/.npm-global/bin/codex", "\(home)/.bun/bin/codex",
        ]
        return candidates.lazy.compactMap(resolve).first(where: isOfficialBinary)
    }

    func generate(instructions: String, input: String, audio: AudioClip?, references: [AudioClip] = [],
                  preparedTextModel: ModelDescriptor? = nil,
                  onPhase: ModelClient.PhaseHandler? = nil,
                  onDelta: ModelClient.AnswerDelta? = nil) async throws -> String {
        let selected: ModelDescriptor
        if audio == nil, let preparedTextModel { selected = preparedTextModel }
        else { selected = try await selectModel(audio: audio != nil) }
        return try await withSession(model: selected) { session in
            try session.generate(model: selected.id, instructions: instructions, input: input, audio: audio,
                                 references: references, onDelta: onDelta, onPhase: onPhase)
        }
    }

    func consecutive(instructions: String, initial: String, continuation: String,
                     first: AudioClip, second: AudioClip, references: [AudioClip],
                     delta: @escaping ModelClient.PairDelta, finish: @escaping ModelClient.PairAnswer) async throws {
        let selected = try await selectModel(audio: true)
        try await withSession(model: selected) { session in
            try session.consecutive(model: selected.id, instructions: instructions, initial: initial,
                                    continuation: continuation, first: first, second: second, references: references,
                                    delta: delta, finish: finish)
        }
    }

    func selectModel(audio: Bool) async throws -> ModelDescriptor {
        let requested = configuration.model
        let catalog = try await withSession { try $0.models(includeHidden: !requested.isEmpty) }
        let selected = requested.isEmpty ? catalog.first : catalog.first { $0.id == requested }
        guard let selected else { throw ModelError.codexModel }
        if audio, selected.supportsAudio != true { throw ModelError.audioUnsupported }
        return selected
    }

    func models() async throws -> [ModelDescriptor] {
        try await withSession { try $0.models() }
    }

    private func withSession<T: Sendable>(
        model: ModelDescriptor? = nil, _ operation: @escaping @Sendable (CodexSession) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let path = configuration.codexPath.isEmpty ? Self.executablePath : Self.resolve(configuration.codexPath)
        guard let path else { throw ModelError.codexUnavailable }
        guard Self.isOfficialBinary(path) else { throw ModelError.codexSignature }
        let observer = ModelRequest.observe
        let clips = ModelRequest.clips
        return try await CodexProcess().run(executable: path, model: model) { session in
            try ModelRequest.$observe.withValue(observer) {
                try ModelRequest.$clips.withValue(clips) { try operation(session) }
            }
        }
    }

    /// npm's codex.js normally spawns a native executable. Launch that binary directly so the
    /// sandbox never needs permission to start child processes or a general-purpose interpreter.
    static func resolve(_ path: String) -> String? {
        guard path.hasPrefix("/"), isExecutable(path) else { return nil }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard target.lastPathComponent == "codex.js" else { return target.path }
        let package = target.deletingLastPathComponent().deletingLastPathComponent()
        let roots = [
            package.appendingPathComponent("node_modules/@openai/codex-darwin-arm64"),
            package.deletingLastPathComponent().appendingPathComponent("codex-darwin-arm64"),
            package,
        ]
        return roots.lazy.map {
            $0.appendingPathComponent("vendor/aarch64-apple-darwin/bin/codex").resolvingSymlinksInPath().path
        }.first(where: isExecutable)
    }

    private static func isExecutable(_ path: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        return (try? URL(fileURLWithPath: path).resolvingSymlinksInPath()
            .resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    /// Only the vendor-signed CLI may use the user's Codex session. Validate
    /// again immediately before launching even when the path came from Settings.
    static func isOfficialBinary(_ path: String) -> Bool {
        var code: SecStaticCode?
        var rule: SecRequirement?
        let requirement = #"anchor apple generic and identifier "codex" and certificate leaf[subject.O] = "OpenAI OpCo, LLC""#
        let url = URL(filePath: path) as CFURL
        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule
        else { return false }
        return SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
    }
}
