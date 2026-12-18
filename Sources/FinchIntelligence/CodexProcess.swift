import Darwin
import Foundation
import Synchronization

/// One sandboxed, short-lived stdio process per operation. Blocking pipe I/O stays off Swift's
/// cooperative pool. Cancellation also interrupts a blocked read or write.
final class CodexProcess: Sendable {
    private struct State {
        var cancelled = false
        var process: Process?
    }

    private let state = Mutex(State())

    func run<T: Sendable>(
        executable: String, model: ModelDescriptor?,
        operation: @escaping @Sendable (CodexSession) throws -> T
    ) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try self.runBlocking(executable: executable, model: model, operation: operation)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error as? ModelError ?? ModelError.codexFailed)
                    }
                }
            }
        } onCancel: { cancel() }
    }

    private func cancel() {
        state.withLock { state in
            state.cancelled = true
            if let process = state.process, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    private func runBlocking<T>(
        executable: String, model: ModelDescriptor?, operation: (CodexSession) throws -> T
    ) throws -> T {
        let files = FileManager.default
        // Seatbelt evaluates physical paths. Foundation's resolvingSymlinksInPath can still
        // present /private/var as /var, so obtain the canonical parent before creating the child.
        guard let parent = try files.temporaryDirectory.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else {
            throw ModelError.codexIsolation
        }
        let work = URL(fileURLWithPath: parent).appendingPathComponent("Voxwing-\(UUID())")
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }
        let home = files.homeDirectoryForCurrentUser.appendingPathComponent(".codex").resolvingSymlinksInPath()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = try Self.arguments(executable: executable, work: work, home: home, model: model)
        process.currentDirectoryURL = work
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": work.path, "TMPDIR": work.path,
            "CODEX_HOME": home.path, "LANG": "en_US.UTF-8",
        ]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let stream = CodexPipe(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        guard fcntl(stream.input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw ModelError.codexIsolation }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try state.withLock {
            guard !$0.cancelled else { throw CancellationError() }
            do { try process.run() } catch { throw ModelError.codexIsolation }
            $0.process = process
        }
        defer {
            try? stream.input.close()
            try? stream.output.close()
            if exited.wait(timeout: .now() + 0.5) == .timedOut { cancel() }
            process.waitUntilExit()
            state.withLock { $0.process = nil }
        }
        let session = CodexSession(write: stream.write, read: stream.read)
        try session.initialize()
        return try operation(session)
    }

    static func arguments(
        executable: String, work: URL, home: URL, model: ModelDescriptor?
    ) throws -> [String] {
        var arguments = [
            "-D", "CLI=\(executable)", "-D", "CODEX=\(home.path)", "-D", "WORK=\(work.path)",
            "-D", "USERHOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
            "-p", sandbox, executable, "app-server", "--stdio", "--strict-config",
        ]
        let disabled = [
            "apps", "plugins", "hooks", "memories", "shell_tool", "unified_exec", "view_image",
            "image_generation", "browser_use", "computer_use", "config_tools", "remote_control",
            "multi_agent_v2", "code_mode", "code_mode_host", "goals", "request_permissions_tool",
            "tool_suggest", "shell_snapshot", "skill_mcp_dependency_install",
        ]
        var settings = [
            "model_provider=\"openai\"", "approval_policy=\"never\"", "sandbox_mode=\"read-only\"",
            "web_search=\"disabled\"", "skills.include_instructions=false", "skills.bundled.enabled=false",
            "project_doc_max_bytes=0", "include_apps_instructions=false", "include_environment_context=false",
            "include_permissions_instructions=false", "include_collaboration_mode_instructions=false",
            "agents.enabled=false", "tools.update_plan.enabled=false", "tools.experimental_request_user_input.enabled=false",
            "analytics.enabled=false", "history.persistence=\"none\"", "log_dir=\".\"", "sqlite_home=\".\"",
        ]
        if let model {
            // Model-owned defaults can expose tools despite feature flags. Use the supported
            // startup catalog setting with this one discovered model and no tool capabilities.
            var entry: [String: Any] = [
                "slug": model.id, "display_name": model.id, "supported_reasoning_levels": [],
                "shell_type": "disabled", "visibility": "list", "supported_in_api": true, "priority": 1,
                "support_verbosity": false, "tool_mode": "direct", "experimental_supported_tools": [],
                "input_modalities": model.supportsAudio == true ? ["text", "audio"] : ["text"],
                "truncation_policy": ["mode": "bytes", "limit": 10_000] as [String: Any],
                "base_instructions": "Use no tools and produce text only.",
            ]
            if model.id == "gpt-6.3-astra" {
                entry["supported_reasoning_levels"] = [["effort": "xhigh", "description": "Extra high"]]
                entry["default_reasoning_level"] = "xhigh"
            }
            let data = try JSONSerialization.data(withJSONObject: ["models": [entry]])
            try data.write(to: work.appendingPathComponent("models.json"))
            settings.append("model_catalog_json=\"models.json\"")
        }
        for setting in settings { arguments += ["-c", setting] }
        for feature in disabled { arguments += ["--disable", feature] }
        return arguments
    }

    // macOS Seatbelt independently blocks user files (including config, MCP and history),
    // shell launch and child processes. Only Codex itself handles its existing sign-in.
    // The app never opens credential files or requests an access token.
    private static let sandbox = #"""
    (version 1)
    (allow default)
    (deny process-fork process-exec)
    (allow process-exec (literal (param "CLI")))
    (deny file-read* file-write* (with errno 2))
    (allow file-read-metadata (literal "/Users") (literal (param "USERHOME")) (literal (param "CODEX"))
        (require-all (require-not (subpath "/Users")) (require-not (subpath "/Volumes"))
            (require-not (subpath (param "USERHOME")))))
    (allow file-read* (literal "/") (subpath "/System/Library") (subpath "/usr/share") (subpath "/usr/lib")
        (subpath "/Library/Apple") (literal "/dev/random") (literal "/dev/urandom")
        (subpath "/Library/Managed Preferences") (subpath "/private/etc") (subpath "/private/var/db")
        (literal (param "CLI")))
    (allow file-read* file-write* (subpath (param "WORK")) (literal "/dev/null")
        (literal (string-append (param "CODEX") "/installation_id"))
        (literal (string-append (param "CODEX") "/auth.json"))
        (literal (string-append (param "CODEX") "/auth.lock"))
        (require-all (subpath (param "CODEX")) (regex #"/\.auth-[^/]+$")))
    """#
}

final class CodexPipe {
    let input: FileHandle
    let output: FileHandle
    private var buffer = Data()

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }

    func write(_ message: CodexSession.Object) throws {
        var data = try JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes)
        data.append(10)
        try input.write(contentsOf: data)
    }

    func read() throws -> CodexSession.Object {
        // A userMessage notification can echo the whole base64 recording.
        var line = Data()
        while true {
            let end = buffer.firstIndex(of: 10)
            line.append(buffer[..<(end ?? buffer.endIndex)])
            guard line.count <= 64 * 1_024 * 1_024 else { throw ModelError.invalidResponse }
            if let end {
                buffer.removeSubrange(...end)
                guard let object = try JSONSerialization.jsonObject(with: line) as? CodexSession.Object else {
                    throw ModelError.invalidResponse
                }
                return object
            }
            // FileHandle.read(upToCount:) can block for the full count on an open Darwin pipe.
            // A single read(2) returns each short JSON-RPC reply while stdin is still open.
            var chunk = Data(count: 65_536)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
            if count == -1, errno == EINTR {
                buffer.removeAll()
                continue
            }
            guard count > 0 else { throw ModelError.codexFailed }
            buffer = chunk.prefix(count)
        }
    }
}
