import Foundation
import Synchronization
import Testing
@testable import FinchIntelligence

struct CodexTests {
    @Test func recordsOnlyPerTurnUsageNotThreadTotals() throws {
        let usage: [String: Any] = ["method": "thread/tokenUsage/updated", "params": [
            "threadId": "A", "turnId": "T", "tokenUsage": [
                "total": ["totalTokens": 190], "last": ["inputTokens": 15, "outputTokens": 10,
                                                         "reasoningOutputTokens": 7, "totalTokens": 25],
            ],
        ] as [String: Any]]
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [
            usage, completedTurn([["type": "agentMessage", "phase": "final_answer", "text": "ok"]]),
        ])
        let records = Mutex<[ModelRequest]>([])
        try ModelRequest.$observe.withValue({ value in records.withLock { if !value.running { $0.append(value) } } }) {
            _ = try rpc.session.generate(model: "gpt-6.3-astra", instructions: "", input: "x", audio: nil)
        }
        let saved = records.withLock { $0 }
        #expect(saved.count == 1 && saved.first?.total == 25 && saved.first?.reasoning == 7)
    }

    @Test func progressOnlyObservesTheRequestedTurnAndPublicAnswer() throws {
        func item(_ type: String, _ turn: String, phase: String = "final_answer") -> [String: Any] {
            ["method": "item/started", "params": ["threadId": "A", "turnId": turn,
                "item": ["id": "event", "type": type, "phase": phase]] as [String: Any]]
        }
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [
            item("agentMessage", "U"), item("agentMessage", "T", phase: "commentary"),
            item("reasoning", "T"), item("reasoning", "T"), item("agentMessage", "T"),
            completedTurn([["type": "agentMessage", "phase": "final_answer", "text": "Done"]]),
        ])
        let phases = Mutex<[ModelClient.RequestPhase]>([])
        let answer = try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Test", input: "Test",
            audio: nil, onPhase: { stage in phases.withLock { $0.append(stage) } })
        #expect(answer == "Done")
        #expect(phases.withLock { $0 } == [.waiting, .reasoning, .answering])
    }

    @Test func onlyDeltasFromTheCurrentPublicAnswerAreForwarded() throws {
        func start(_ id: String, _ phase: String) -> [String: Any] {
            let item = ["id": id, "type": "agentMessage", "phase": phase]
            return ["method": "item/started", "params": ["threadId": "A", "turnId": "T", "item": item] as [String: Any]]
        }
        func delta(_ id: String, _ text: String, turn: String = "T", thread: String = "A") -> [String: Any] {
            ["method": "item/agentMessage/delta", "params": ["threadId": thread, "turnId": turn, "itemId": id, "delta": text]]
        }
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [
            delta("F", "no start"), start("C", "commentary"), delta("C", "commentary"),
            start("F", "final_answer"), delta("F", "other turn", turn: "U"),
            delta("F", "other thread", thread: "B"), delta("C", "other item"),
            ["method": "item/reasoning/textDelta", "params": ["itemId": "F", "threadId": "A", "turnId": "T", "delta": "hidden"]],
            delta("F", "你"), delta("F", "好"),
            completedTurn([["type": "agentMessage", "phase": "final_answer", "text": "你好。"]]),
        ])
        let stream = Mutex("")
        let final = try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Test", input: "Test", audio: nil) { part in
            stream.withLock { $0 += part }
        }
        #expect(stream.withLock { $0 } == "你好")
        #expect(final == "你好。")
    }

    @Test func queuedCancellationCannotStealACodexSlot() async throws {
        let pool = CodexSessionPool()
        let started = Mutex(0)
        let tasks = (0..<5).map { _ in
            Task { @Sendable in
                try await pool.withSlot {
                    started.withLock { $0 += 1 }
                    try await Task.sleep(for: .seconds(10))
                }
            }
        }
        defer { for task in tasks { task.cancel() } }
        for _ in 0..<300 where started.withLock({ $0 }) < 5 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(started.withLock { $0 } == 5)
        let cancelled = Task { try await pool.withSlot { Issue.record("Cancelled request was admitted") } }
        for _ in 0..<300 where await pool.waitingCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await pool.waitingCount == 1)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await pool.waitingCount == 0)
        let next = Task { try await pool.withSlot { 42 } }
        for _ in 0..<300 where await pool.waitingCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await pool.waitingCount == 1)
        tasks[0].cancel()
        #expect(try await next.value == 42)
        #expect(await pool.waitingCount == 0)
    }

    @Test func signedInCLIDoesNotRequestCredentialsOrUseAPIBilling() throws {
        for mode in ["apikey", "chatgpt", "chatgptAuthTokens", "agentIdentity"] {
            let rpc = ScriptedCodex([[:], ["authMethod": mode]])
            if mode == "chatgpt" { try rpc.session.initialize() }
            else { #expect(throws: ModelError.codexLogin) { try rpc.session.initialize() } }
            #expect(rpc.methods == ["initialize", "initialized", "getAuthStatus"])
            #expect(rpc.sent.last?["includeToken"] as? Bool == false)
            #expect(rpc.sent.last?["refreshToken"] as? Bool == false)
        }
    }

    @Test func repeatedModelCursorFailsInsteadOfLooping() throws {
        let page: [String: Any] = ["data": [], "nextCursor": "again"]
        let rpc = ScriptedCodex([page, page])
        #expect(throws: ModelError.invalidResponse) { try rpc.session.models() }
    }

    @Test func aDifferentTurnCannotSupplyTheAnswer() throws {
        let other: [String: Any] = [
            "method": "turn/completed",
            "params": ["threadId": "other", "turn": ["id": "T", "status": "completed"]] as [String: Any],
        ]
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [other])
        #expect(throws: ModelError.codexFailed) {
            try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Transcribe", input: "One", audio: nil)
        }
    }

    @Test func onlyKnownCodexErrorCodesReachTheUI() throws {
        let cases: [(String, ModelError)] = [
            ("unauthorized", .codexLogin), ("modelNotFound", .codexModel),
            ("contextWindowExceeded", .contextExceeded), ("sandboxError", .codexIsolation),
            ("arbitrary text", .codexFailed),
        ]
        for (code, expected) in cases {
            let failure = ["codexErrorInfo": code, "message": "sensitive content"]
            let event: [String: Any] = ["method": "error", "params": ["error": failure]]
            let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [event])
            #expect(throws: expected) {
                try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Transcribe", input: "One", audio: nil)
            }
        }
    }

    @Test func durationRejectionIsRecognizedBothAtStartAndDuringTheTurn() throws {
        let failure = ["message": "The audio input is too long. Private details.", "codexErrorInfo": "badRequest"]
        let event: [String: Any] = ["method": "error", "params": ["error": failure]]
        let direct = ScriptedCodex([privateThread], events: [["id": 2, "error": failure]])
        let deferred = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [event])
        for rpc in [direct, deferred] {
            #expect(throws: ModelError.audioDuration) {
                try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Transcribe", input: "One", audio: nil)
            }
        }
    }

    @Test func npmLauncherResolvesToNativeAppleSiliconBinary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent("@openai/codex/bin/codex.js")
        let executable = root.appendingPathComponent("@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex")
        for url in [launcher, executable] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let link = root.appendingPathComponent("codex")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: launcher)
        #expect(CodexProvider.resolve(link.path) == executable.resolvingSymlinksInPath().path)
        #expect(CodexProvider.resolve("codex") == nil)
        #expect(CodexProvider.resolve(root.path) == nil)
        #expect(!CodexProvider.isOfficialBinary(executable.path))
        #expect(!CodexProvider.isOfficialBinary("/usr/bin/true"))
    }

    @Test func catalogCollectsAllPagesAndFlagsOnlyAdvertisedAudio() throws {
        let rpc = ScriptedCodex([
            ["data": [["model": "text", "displayName": "Text", "inputModalities": ["text"]]], "nextCursor": "cursor"],
            ["data": [["model": "gpt-6.3-astra", "displayName": "Astra", "inputModalities": ["text", "audio"],
                       "contextWindow": 272_000, "maxContextWindow": 872_000, "isDefault": true]]],
        ])
        let catalog = try rpc.session.models()
        #expect(catalog.map(\.id) == ["gpt-6.3-astra", "text"])
        #expect(catalog.map(\.supportsAudio) == [true, false])
        #expect(catalog.map(\.contextWindow) == [272_000, nil])
        #expect(rpc.sent.last?["cursor"] as? String == "cursor")
    }

    @Test func aTurnIsPrivateAndReturnsOnlyItsFinalMessage() throws {
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [
            completedTurn([
                ["type": "reasoning", "text": "not for display"],
                ["type": "agentMessage", "phase": "commentary", "text": "progress"],
                ["type": "agentMessage", "phase": "final_answer", "text": "finished"],
            ]),
        ])
        let text = try rpc.session.generate(
            model: "gpt-6.3-astra", instructions: "Transcribe", input: "One",
            audio: AudioClip(format: "wav", data: try #require(Data(base64Encoded: fixtureWAV))),
            references: [AudioClip(format: "mp3", data: Data([1])), AudioClip(format: "mp3", data: Data([2]))]
        )
        #expect(text == "finished")
        #expect(rpc.sent.count == 2)
        let start = try #require(rpc.sent.first)
        #expect(start["ephemeral"] as? Bool == true)
        #expect(start["modelProvider"] as? String == "openai")
        #expect((start["config"] as? [String: String])?["model_reasoning_effort"] == "xhigh")
        #expect(start["approvalPolicy"] as? String == "never")
        #expect(start["environments"] as? [String] == [])
        #expect(start["sandbox"] as? String == "read-only")
        let turn = try #require(rpc.sent.last)
        #expect(turn["effort"] as? String == "xhigh")
        #expect(turn["environments"] as? [String] == [])
        let parts = try #require(turn["input"] as? [[String: Any]])
        #expect(parts.first?["text"] as? String == "One")
        #expect(parts.compactMap { $0["url"] as? String } == [
            "data:audio/mpeg;base64,AQ==", "data:audio/mpeg;base64,Ag==", "data:audio/wav;base64," + fixtureWAV
        ])
        #expect(parts.last?["type"] as? String == "audio")
        #expect(parts.last?["url"] as? String == "data:audio/wav;base64," + fixtureWAV)
    }

    @Test func isolationMustBeConfirmedBeforeSendingContent() throws {
        for field in ["thread", "modelProvider", "approvalPolicy", "sandbox", "instructionSources", "model"] {
            var unsafe = privateThread
            unsafe.removeValue(forKey: field)
            let rpc = ScriptedCodex([unsafe])
            #expect(throws: ModelError.codexIsolation) {
                try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Transcribe", input: "Sensitive", audio: nil)
            }
            #expect(rpc.sent.count == 1)
            #expect(!String(describing: rpc.sent).contains("Sensitive"))
        }
    }

    @Test func serverRequestsAndActionsFailClosed() throws {
        for event: [String: Any] in [
            ["id": 13, "method": "item/commandExecution/requestApproval", "params": [:]],
            ["method": "item/started", "params": ["item": ["type": "mcpToolCall"]]],
            completedTurn([["type": "commandExecution"]]),
        ] {
            let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [event])
            #expect(throws: ModelError.codexIsolation) {
                try rpc.session.generate(model: "gpt-6.3-astra", instructions: "Transcribe", input: "One", audio: nil)
            }
        }
    }

    private var privateThread: [String: Any] {
        [
            "thread": ["id": "A", "environments": [], "ephemeral": true] as [String: Any],
            "instructionSources": [], "model": "gpt-6.3-astra", "modelProvider": "openai",
            "approvalPolicy": "never", "approvalsReviewer": "user",
            "sandbox": ["networkAccess": false, "type": "readOnly"] as [String: Any],
        ]
    }

    @Test func continuationUsesOnePrivateThreadAndSendsEachSampleOnlyOnce() throws {
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]], ["turn": ["id": "U"]]], events: [
            completedTurn([["type": "agentMessage", "phase": "final_answer", "text": "one"]]),
            completedTurn([["type": "agentMessage", "phase": "final_answer", "text": "two"]], id: "U")
        ])
        let answers = Mutex<[String]>([])
        try rpc.session.consecutive(model: "gpt-6.3-astra", instructions: "rules", initial: "first", continuation: "second",
            first: AudioClip(format: "mp3", data: Data([1])), second: AudioClip(format: "mp3", data: Data([2])),
            references: [AudioClip(format: "mp3", data: Data([3]))], delta: { _, _ in },
            finish: { index, answer in answers.withLock { $0.append("\(index):\(answer)") } })
        #expect(answers.withLock { $0 } == ["0:one", "1:two"])
        #expect(rpc.methods == ["thread/start", "turn/start", "turn/start"])
        #expect(rpc.sent.dropFirst().compactMap { $0["threadId"] as? String } == ["A", "A"])
        let parts = try rpc.sent.dropFirst().map { try #require($0["input"] as? [[String: Any]]) }
        #expect(parts[0].count == 3)
        #expect(parts[1].count == 2)
        #expect(parts[1].first?["text"] as? String == "second")
        #expect(parts[1].last?["url"] as? String == "data:audio/mpeg;base64,Ag==")
    }

    @Test func invalidFirstResponsePreventsSecondUpload() throws {
        let rpc = ScriptedCodex([privateThread, ["turn": ["id": "T"]]], events: [
            completedTurn([["type": "agentMessage", "phase": "final_answer", "text": "invalid"]])
        ])
        let clip = AudioClip(format: "mp3", data: Data([1]))
        #expect(throws: ModelError.invalidResponse) {
            try rpc.session.consecutive(model: "gpt-6.3-astra", instructions: "rules", initial: "first", continuation: "second",
                first: clip, second: clip, references: [], delta: { _, _ in }, finish: { _, _ in throw ModelError.invalidResponse })
        }
        #expect(rpc.methods == ["thread/start", "turn/start"])
    }

    private func completedTurn(_ items: [[String: Any]], id: String = "T") -> [String: Any] {
        let turn: [String: Any] = ["id": id, "status": "completed", "items": items]
        return ["method": "turn/completed", "params": ["threadId": "A", "turn": turn] as [String: Any]]
    }
}

private final class ScriptedCodex {
    var sent: [[String: Any]] = []
    var methods: [String] = []
    private var results: [[String: Any]]
    private var events: [[String: Any]]
    private var pending: [String: Any]?

    init(_ results: [[String: Any]], events: [[String: Any]] = []) {
        self.results = results
        self.events = events
    }

    var session: CodexSession {
        CodexSession(write: { message in
            self.methods.append(try #require(message["method"] as? String))
            self.sent.append(try #require(message["params"] as? [String: Any]))
            if message["id"] == nil { return }
            let id = try #require(message["id"] as? Int)
            if self.results.isEmpty, let reply = self.events.first, reply["error"] != nil {
                self.pending = ["id": id, "error": self.events.removeFirst()["error"] as Any]
                return
            }
            guard !self.results.isEmpty else { throw ModelError.codexFailed }
            self.pending = ["id": id, "result": self.results.removeFirst()]
        }, read: {
            if let pending = self.pending {
                self.pending = nil
                return pending
            }
            guard !self.events.isEmpty else { throw ModelError.codexFailed }
            return self.events.removeFirst()
        })
    }
}
