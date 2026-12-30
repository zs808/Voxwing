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
    var model = "" { didSet { if oldValue != model { clearMetadata() } } }
    var api: ModelAPI = .chatCompletions { didSet { if oldValue != api { clearMetadata() } } }
    var baseURL = "" { didSet { if oldValue != baseURL { clearMetadata() } } }
    var codexPath = "" { didSet { if oldValue != codexPath { clearMetadata() } } }
    var speech: SpeechAPI?
    var supportsAudio: Bool?
    var contextWindow: Int?
    var maxAudioSeconds: Int?
    var maxOutputTokens: Int?

    private mutating func clearMetadata() {
        supportsAudio = nil
        contextWindow = nil
        maxAudioSeconds = nil
        maxOutputTokens = nil
    }

    var acceptsAudio: Bool { supportsAudio != false && model.nonEmpty != nil }
    var canTranscribe: Bool { speech != nil ? speech?.model.nonEmpty != nil : acceptsAudio }
    var displayModel: String {
        model == "gpt-6.3-astra" ? model + " · xhigh" : model
    }

    mutating func select(_ descriptor: ModelDescriptor) {
        model = descriptor.id
        supportsAudio = descriptor.supportsAudio
        contextWindow = descriptor.contextWindow
        maxAudioSeconds = descriptor.maxAudioSeconds
        maxOutputTokens = descriptor.maxOutputTokens
    }

    mutating func enterModel(_ id: String, catalog: [ModelDescriptor]) {
        if let match = catalog.first(where: { $0.id == id.trimmed }) {
            select(match)
        } else {
            model = id
        }
    }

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

enum MeetingTitlePolicy: String, Codable, CaseIterable {
    case keep, defaults, always

    func generatesTitle(for note: Meeting) -> Bool {
        switch self {
        case .keep: false
        case .always: true
        case .defaults:
            // Older imports didn't record the origin of a generic recorder filename.
            note.calendarTitle == nil && (note.defaultTitle == true ||
                (note.defaultTitle == nil && note.origin == .imported && note.title.trimmed.lowercased() == "audio"))
        }
    }
}

struct Preferences: Codable, Equatable {
    var processingWorkflow: ProcessingWorkflow?
    private var manualRecapDefaults: Bool? = true
    var finishedSetup = false
    var detectMeetings = true
    var includeUnknown = false
    var ignoreApps = ""
    var stopAfterCall = true
    var autoStart = false
    var automaticCallWorkflow: AutomaticCallWorkflow?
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
    var personalVoiceID: UUID?
    private var reviewTurns: Bool?
    private var reviewBackend: TurnBackend?
    var voiceBackend: TurnBackend {
        get { reviewBackend ?? .neuralEngine }
        set { reviewBackend = newValue }
    }
    var voiceReview: Bool {
        get { reviewTurns ?? true }
        set { reviewTurns = newValue }
    }
    private var learnOnConfirmation: Bool?
    var learnVoices: Bool {
        get { learnOnConfirmation ?? true }
        set { learnOnConfirmation = newValue }
    }
    var removeEcho = false
    var lifetime = AudioLifetime.keep
    var writer: Writer = .extracts
    var template = NoteTemplate.automatic
    var templateStorage: RecapTemplates.Storage?
    private var generateDefaultTitles: Bool?
    private var savedTitlePolicy: MeetingTitlePolicy?
    var titlePolicy: MeetingTitlePolicy {
        get { savedTitlePolicy ?? (generateDefaultTitles == false ? .keep : .defaults) }
        set { savedTitlePolicy = newValue }
    }
    var instructions = ""
    var language = ""
    var endpoints: [String: Endpoint] = [:]
    var automaticallySummarize = false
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
        let apiAudio = writer == .openAI && (endpoint.acceptsAudio || ModelConfiguration.isAstra(endpoint.transcriptionModel))
        return compressAudio && (writer == .codex || apiAudio) ? compressionKbps : nil
    }
    var audioClipSeconds: Int = 300
    private var codexClipSeconds: Int?
    private var codexContinuation: Bool?
    private var clipSecondsByWriter: [String: Int]?

    /// Zero selects automatic planning. Older versions always wrote the
    /// shared 300-second default, even if the picker had never been touched.
    var transcriptionSeconds: Int {
        set {
            if clipSecondsByWriter == nil { clipSecondsByWriter = [:] }
            clipSecondsByWriter?[writer.rawValue] = newValue
        }
        get {
            if let chosen = clipSecondsByWriter?[writer.rawValue] { return chosen }
            if writer == .codex, let codexClipSeconds { return codexClipSeconds }
            return audioClipSeconds == 300 ? 0 : audioClipSeconds
        }
    }

    var continuePairs: Bool {
        get { writer == .codex && codexContinuation == true }
        set { codexContinuation = newValue }
    }

    var theme = DisplayTheme.system
    var floatingControls = true

    var speech: SpeechSettings {
        SpeechSettings(locale: locale, hints: phrases.components(separatedBy: .newlines))
    }

    var exclusions: Set<String> {
        Set(ignoreApps.split(whereSeparator: { $0 == "," || $0.isNewline }).compactMap { String($0).nonEmpty })
    }

    var endpoint: Endpoint {
        get {
            let result = endpoints[writer.rawValue] ?? writer.defaultSettings
            guard writer == .openAI, result.api != .responses else { return result }
            // A format migration retains catalog facts about the same model.
            return Endpoint(model: result.model, api: .responses, baseURL: result.baseURL,
                            codexPath: result.codexPath, speech: result.speech, supportsAudio: result.supportsAudio,
                            contextWindow: result.contextWindow, maxAudioSeconds: result.maxAudioSeconds,
                            maxOutputTokens: result.maxOutputTokens)
        }
        set { endpoints[writer.rawValue] = newValue }
    }

    var keyAccount: String {
        SecureStore.account(provider: writer.rawValue, address: writer.editableEndpoint ? endpoint.baseURL.trimmed : "")
    }

    func configuration() throws -> ModelConfiguration? {
        guard writer.provider != nil else { return nil }
        let key = writer.supportsKey ? try SecureStore.readString(keyAccount) : ""
        return configuration(key: key)
    }

    // A duration preview only needs the model metadata, never Keychain access.
    func configuration(key: String) -> ModelConfiguration? {
        guard let provider = writer.provider else { return nil }
        let config = endpoint
        return ModelConfiguration(provider: provider, model: config.model, api: config.api,
                                  baseURL: config.baseURL, apiKey: key, codexPath: config.codexPath,
                                  timeout: audioTimeout,
                                  speech: provider.hasSpeechAPI ? config.speech : nil, supportsAudio: config.supportsAudio,
                                  contextWindow: config.contextWindow, maxAudioSeconds: config.maxAudioSeconds,
                                  maxOutputTokens: config.maxOutputTokens)
    }

    private var audioTimeout: TimeInterval {
        guard endpoint.canTranscribe else { return 240 }
        return transcriptionSeconds == 0 || transcriptionSeconds > 300 ? 1200 : 480
    }

    static func read(from storage: NotebookVault) throws -> Self {
        var stored = try storage.loadSettings(Self.self) ?? Self()
        // Older versions saved default-on flags even without an explicit choice.
        // Keep the existing file format and respect later opt-ins on restart.
        if stored.manualRecapDefaults != true {
            stored.automaticallySummarize = false
            stored.processingWorkflow?.after.summarize = false
            stored.processingWorkflow?.imported.summarize = false
            stored.processingWorkflow?.summarizeDiscussion = false
            stored.manualRecapDefaults = true
        }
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
