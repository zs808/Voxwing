import FinchEngine
import Foundation

enum RecognitionTab: String, CaseIterable, Identifiable {
    case settings = "Recognition settings", library = "Voice library"
    var id: String { rawValue }
}

enum WorkflowEngine: String, Codable, CaseIterable {
    case device, codex, openAI

    var writer: Writer? {
        switch self { case .device: nil; case .codex: .codex; case .openAI: .openAI }
    }
    var title: String { writer?.title ?? String(localized: "On this Mac") }
}

/// Saved defaults are suggestions, never a grant to send recordings or reference samples.
struct FileWorkflow: Codable, Equatable {
    typealias Mode = SpeechEnhancement.Mode
    var engine: WorkflowEngine = .device
    var inspect = true
    var enhance: Mode = .automatic
    var compress: Mode = .always
    var transcribe: Mode = .automatic
    var canMatch = true
    // Derived per job. The two trigger switches are the only persisted overrides.
    enum CodingKeys: String, CodingKey {
        case engine, inspect, enhance, compress, transcribe, summarize
    }
    var summarize = false

    var measuresAudio: Bool { inspect || enhance != .off }

    /// Suggested names do not unify the underlying IDs.
    func clusterLocally(_ speakers: [Speaker], installed: Bool, unresolved: Bool = false) -> Bool {
        guard installed, canMatch else { return false }
        if speakers.count(where: \.canAlignByVoice) > 1 { return true }
        return unresolved || speakers.contains { $0.needsName && $0.voiceSuggestion != true }
    }

    func shouldArchive(seconds: Double) -> Bool {
        compress == .always || compress == .automatic && seconds >= 30
    }

    func needsLocalPass(_ note: Meeting) -> Bool {
        guard transcribe != .off else { return false }
        if note.utterances.isEmpty { return true }
        guard note.origin != .imported, !note.utterances.contains(where: \.edited) else { return false }
        return transcribe == .always || !note.warnings.isEmpty
    }
}

enum SplitMode: String, Codable { case off, suggest, automatic }

struct ProcessingWorkflow: Codable, Equatable {
    private var resumePrompts: Bool?
    private var splitPolicy: SplitMode?
    private var extraRecap: Bool?
    var promptToResume: Bool {
        get { resumePrompts ?? true }
        set { resumePrompts = newValue }
    }
    var splitMode: SplitMode {
        get { splitPolicy ?? .suggest }
        set { splitPolicy = newValue }
    }
    var summarizeDiscussion: Bool {
        get { extraRecap ?? false }
        set { extraRecap = newValue }
    }
    var shared = FileWorkflow()
    var recognizeAfter = true
    var recognizeImports = true
    var playbackEnhanced = true
    var transcriptionEnhanced = true
    var voicesEnhanced = false

    var after: FileWorkflow { plan(recognizeAfter) }
    var imported: FileWorkflow { plan(recognizeImports) }

    private func plan(_ enabled: Bool) -> FileWorkflow {
        var result = shared
        result.canMatch = enabled
        return result
    }

    init(migrating old: Preferences) {
        shared.compress = old.compressAudio ? .always : .off
    }

    // Old settings were independent. Read those keys once, never write them back.
    private enum Legacy: String, CodingKey {
        case after, imported, liveEngine, match, separate
    }
    private enum CodingKeys: String, CodingKey {
        case shared, recognizeAfter, recognizeImports, resumePrompts, splitPolicy, extraRecap
        case playbackEnhanced, transcriptionEnhanced, voicesEnhanced
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        resumePrompts = try values.decodeIfPresent(Bool.self, forKey: .resumePrompts)
        splitPolicy = try values.decodeIfPresent(SplitMode.self, forKey: .splitPolicy)
        extraRecap = try values.decodeIfPresent(Bool.self, forKey: .extraRecap)
        playbackEnhanced = try values.decodeIfPresent(Bool.self, forKey: .playbackEnhanced) ?? true
        transcriptionEnhanced = try values.decodeIfPresent(Bool.self, forKey: .transcriptionEnhanced) ?? true
        voicesEnhanced = try values.decodeIfPresent(Bool.self, forKey: .voicesEnhanced) ?? false
        if let current = try values.decodeIfPresent(FileWorkflow.self, forKey: .shared) {
            shared = current
            recognizeAfter = try values.decodeIfPresent(Bool.self, forKey: .recognizeAfter) ?? true
            recognizeImports = try values.decodeIfPresent(Bool.self, forKey: .recognizeImports) ?? true
            return
        }
        let old = try decoder.container(keyedBy: Legacy.self)
        let recorded = try old.decode(FileWorkflow.self, forKey: .after)
        let imported = try old.decode(FileWorkflow.self, forKey: .imported)
        let live = try old.decodeIfPresent(WorkflowEngine.self, forKey: .liveEngine) ?? .device
        func enabled(_ key: Legacy) throws -> Bool {
            let section = try old.nestedContainer(keyedBy: Legacy.self, forKey: key)
            return try section.decode(Bool.self, forKey: .match) && section.decode(Bool.self, forKey: .separate)
        }
        recognizeAfter = try enabled(.after)
        recognizeImports = try enabled(.imported)
        shared = recorded
        // Prefer the previous recording provider. An import still needs explicit cloud consent.
        if recorded.engine == .device {
            shared.engine = live != .device ? live : imported.engine
        }
        shared.transcribe = recorded.transcribe == .off && imported.transcribe == .off ? .off : .automatic
        shared.summarize = recorded.summarize && imported.summarize
        if !shared.summarize { extraRecap = false }
    }

    func file(for note: Meeting) -> FileWorkflow { note.origin == .imported ? imported : after }
}

/// A separate, revocable opt-in. Changing providers or extending the allowlist
/// cannot silently extend the prior grant. Never includes voice references.
struct AutomaticCallWorkflow: Codable, Equatable {
    let id: UUID
    let provider: WorkflowEngine
    let apps: Set<String>

    func matches(_ settings: Preferences) -> Bool {
        provider != .device && provider == settings.automaticEngine &&
            apps == settings.eligibleAutomaticApps && !apps.isEmpty
    }
}

extension Preferences {
    var afterEngine: WorkflowEngine {
        liveCaptions || workflow.shared.transcribe != .off ? workflow.shared.engine : .device
    }

    // Countdown recordings never stream to a provider. They need an enabled
    // transcription step to create text when live captions would require cloud access.
    var automaticEngine: WorkflowEngine { workflow.after.transcribe == .off ? .device : afterEngine }
    var eligibleAutomaticApps: Set<String> { automaticApps.filter(allowsAutomaticRecording) }

    var automaticCloudEnabled: Bool {
        get { automaticCallWorkflow?.matches(self) == true }
        set {
            let grant = AutomaticCallWorkflow(id: UUID(), provider: automaticEngine, apps: eligibleAutomaticApps)
            automaticCallWorkflow = newValue && grant.matches(self) ? grant : nil
        }
    }

    func permitsAutomaticWorkflow(for app: String, startedWith snapshot: Preferences) -> Bool {
        automaticCloudEnabled && allowsAutomaticRecording(app) && snapshot.allowsAutomaticRecording(app)
            && snapshot.automaticCloudEnabled && automaticCallWorkflow == snapshot.automaticCallWorkflow
    }

    var workflow: ProcessingWorkflow {
        get { processingWorkflow ?? ProcessingWorkflow(migrating: self) }
        set { processingWorkflow = newValue }
    }

    func detectsNoise(for note: Meeting) -> Bool {
        let flow = workflow.file(for: note)
        return matchVoices && flow.canMatch && (flow.transcribe != .off || (note.origin != .imported && liveCaptions))
    }

    /// A per-job snapshot keeps settings changes from redirecting an in-flight request.
    func forWorkflow(_ flow: FileWorkflow) -> Preferences {
        var copy = self
        copy.processingWorkflow = workflow
        copy.compressAudio = flow.compress != .off
        copy.matchVoices = matchVoices && flow.canMatch
        return copy
    }
}
