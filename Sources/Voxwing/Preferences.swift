import FinchEngine
import Foundation

enum Writer: String, Codable, CaseIterable, Identifiable {
    case extracts, apple, ollama, localCompatible, codex, openAI, openRouter, compatible
    var id: String { rawValue }
    var provider: ModelProvider? { ModelProvider(rawValue: rawValue) }
    var isLocal: Bool { provider?.isLocal ?? true }
    var title: String {
        switch self {
        case .extracts: String(localized: "Local excerpts")
        case .apple: String(localized: "Apple Intelligence")
        case .ollama: "Ollama"
        case .localCompatible: String(localized: "Local OpenAI-compatible")
        case .codex: "Codex"
        case .openAI: "OpenAI API"
        case .openRouter: "OpenRouter"
        case .compatible: String(localized: "Custom API")
        }
    }
    var symbol: String {
        switch self {
        case .extracts: "text.quote"
        case .apple: "apple.intelligence"
        case .ollama: "cpu"
        case .localCompatible: "desktopcomputer"
        case .codex: "terminal"
        case .openAI: "waveform.circle"
        case .openRouter: "arrow.triangle.branch"
        case .compatible: "network"
        }
    }
    var supportsAudio: Bool { self != .extracts && self != .apple }
    var editableEndpoint: Bool { self == .compatible || self == .localCompatible || self == .ollama }
    var supportsKey: Bool { [.localCompatible, .compatible, .openAI, .openRouter].contains(self) }
    var defaultSettings: Endpoint {
        switch self {
        case .codex, .openAI: Endpoint(model: "gpt-6.3-astra", api: .responses)
        case .openRouter: Endpoint(model: "openai/gpt-6.3-astra")
        case .ollama: Endpoint(baseURL: "http://127.0.0.1:11434")
        case .localCompatible: Endpoint(baseURL: "http://127.0.0.1:1234/v1")
        default: Endpoint()
        }
    }
}

struct Endpoint: Codable, Equatable, Sendable {
    var model = ""
    var api: ModelAPI = .chatCompletions
    var baseURL = ""
    var codexPath = ""
    var speech: SpeechAPI?

    var transcriptionModel: String { speech?.model ?? model }
}

enum AudioLifetime: String, Codable, CaseIterable, Identifiable {
    case keep = "Until I delete it"
    case onTranscript = "After successful transcription"
    case day = "One day"
    case week = "One week"
    case month = "30 days"
    var id: String { rawValue }
    var days: Int? {
        switch self { case .keep, .onTranscript: nil; case .day: 1; case .week: 7; case .month: 30 }
    }
}

enum DisplayTheme: String, CaseIterable, Identifiable, Codable {
    case system = "System", light = "Light", dark = "Dark"
    var id: String { rawValue }
}

struct Preferences: Codable, Equatable {
    var finishedSetup = false
    var detectMeetings = true
    var includeUnknown = false
    var ignoreApps = ""
    var stopAfterCall = true
    var autoStart = false
    var autoDelay = 10
    private var allowedRecordingIDs: Set<String>? = []

    var automaticApps: Set<String> {
        get { allowedRecordingIDs ?? [] }
        set { allowedRecordingIDs = Set(newValue.map { $0.trimmed.lowercased() }.filter { !$0.isEmpty }) }
    }

    func allowsAutomaticRecording(_ id: String) -> Bool {
        finishedSetup && detectMeetings && autoStart && automaticApps.contains(id.lowercased())
            && !exclusions.contains { $0.caseInsensitiveCompare(id) == .orderedSame }
    }
    var calendar = false
    var calendarReminder = false
    var participantHints = false
    var shortcuts = false
    var agentAccess = false
    var liveCaptions = true
    var locale = Bundle.main.preferredLocalizations.first == "zh-Hans" ? "zh-CN" : "en-US"
    var phrases = ""
    var parakeet = false
    var speakerSeparation = false
    var matchVoices = false
    var removeEcho = false
    var lifetime = AudioLifetime.keep
    var writer: Writer = .extracts
    var template = NoteTemplate.general
    var instructions = ""
    var language = ""
    var endpoints: [String: Endpoint] = [:]
    var automaticallySummarize = true
    // Optional backing fields preserve preferences saved before compression existed.
    private var compressionEnabled: Bool?
    private var compressionRate: Int?
    private var retainPCM: Bool?
    var compressAudio: Bool {
        get { compressionEnabled ?? true }
        set { compressionEnabled = newValue }
    }
    var compressionKbps: Int {
        get { compressionRate.flatMap { AudioCompression.rates.contains($0) ? $0 : nil } ?? 32 }
        set { compressionRate = newValue }
    }
    var keepOriginal: Bool {
        get { retainPCM ?? false }
        set { retainPCM = newValue }
    }
    var uploadKbps: Int? {
        let apiAudio = writer == .openAI && endpoint.api == .responses && endpoint.model == "gpt-6.3-astra"
        return compressAudio && (writer == .codex || apiAudio) ? compressionKbps : nil
    }
    var audioClipSeconds: Int = 300
    var theme = DisplayTheme.system
    var floatingControls = true

    var speech: SpeechSettings {
        SpeechSettings(locale: locale, hints: phrases.components(separatedBy: .newlines))
    }

    var exclusions: Set<String> {
        Set(ignoreApps.split(whereSeparator: { $0 == "," || $0.isNewline }).compactMap { String($0).nonEmpty })
    }

    var endpoint: Endpoint {
        get { endpoints[writer.rawValue] ?? writer.defaultSettings }
        set { endpoints[writer.rawValue] = newValue }
    }

    var keyAccount: String {
        SecureStore.account(provider: writer.rawValue, address: writer.editableEndpoint ? endpoint.baseURL.trimmed : "")
    }

    func configuration() throws -> ModelConfiguration? {
        guard let provider = writer.provider else { return nil }
        let key = writer.supportsKey ? try SecureStore.readString(keyAccount) : ""
        let config = endpoint
        return ModelConfiguration(provider: provider, model: config.model, api: config.api,
                                  baseURL: config.baseURL, apiKey: key, codexPath: config.codexPath,
                                  timeout: config.model == "gpt-6.3-astra" ? 480 : 240,
                                  speech: provider.hasSpeechAPI ? config.speech : nil)
    }

    static func read(from storage: NotebookVault) throws -> Self {
        var stored = try storage.loadSettings(Self.self) ?? Self()
        if stored.allowedRecordingIDs == nil {
            stored.automaticApps = stored.autoStart ? AudioApplication.legacyCallApps : []
        }
        stored.agentAccess = false
        return stored
    }

    func save(to storage: NotebookVault) throws {
        var stored = self
        // Per-meeting choices persist. The global permission lasts one launch,
        // so an interrupted revocation cannot reopen the socket on restart.
        stored.agentAccess = false
        try storage.saveSettings(stored)
    }
}
