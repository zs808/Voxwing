import FinchEngine
import Foundation

enum WorkflowStage: String, CaseIterable, Identifiable {
    case live = "During recording", after = "After recording", imported = "On import"
    var id: Self { self }
}

enum WorkflowEngine: String, Codable, CaseIterable {
    case device, codex, openAI

    var writer: Writer? {
        switch self { case .device: nil; case .codex: .codex; case .openAI: .openAI }
    }
    var title: String { writer?.title ?? String(localized: "On this Mac") }
}

enum WorkflowMerge: String, Codable, CaseIterable {
    case off, automatic, local, astra

    func method(installed: Bool, supportsAstra: Bool) -> SpeakerMergeMethod? {
        switch self {
        case .off: nil
        case .automatic, .local: installed ? .local : nil
        case .astra: supportsAstra ? .astra : nil
        }
    }
}

/// Saved defaults are suggestions, never a grant to send recordings or reference samples.
struct FileWorkflow: Codable, Equatable {
    typealias Mode = SpeechEnhancement.Mode
    var engine: WorkflowEngine = .device
    var inspect = true
    var enhance: Mode = .automatic
    var compress: Mode = .always
    var transcribe: Mode = .automatic
    var separate = true
    var merge: WorkflowMerge = .automatic
    var match = true
    private var quietNoise: Bool?
    var detectNoise: Bool {
        get { quietNoise ?? true }
        set { quietNoise = newValue }
    }
    var summarize = true

    var measuresAudio: Bool { inspect || enhance != .off }
    var canMerge: Bool { separate && merge != .off }
    var canMatch: Bool { separate && match }

    /// A suggested name has not unified the underlying IDs. In Auto, run
    /// the selected local merge on fragmented labels even if local ASR is off.
    func clusterLocally(_ speakers: [Speaker], installed: Bool, separate localSeparation: Bool,
                        unresolved: Bool = false) -> Bool {
        guard installed, canMerge else { return false }
        if merge == .local { return true }
        guard merge == .automatic else { return false }
        if speakers.count(where: \.canAlignByVoice) > 1 { return true }
        return localSeparation && (unresolved || speakers.contains { $0.needsName && $0.voiceSuggestion != true })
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
    var liveEngine: WorkflowEngine = .device
    var liveLabels = true
    var liveReferences = true
    var after = FileWorkflow()
    var imported = FileWorkflow()
    var playbackEnhanced = true
    var transcriptionEnhanced = true
    var voicesEnhanced = false

    init(migrating old: Preferences) {
        after.compress = old.compressAudio ? .always : .off
        after.summarize = old.automaticallySummarize
        imported = after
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
        if liveCaptions && workflow.liveEngine != .device { return workflow.liveEngine }
        return workflow.after.transcribe == .off ? .device : workflow.after.engine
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
        return flow.detectNoise && (flow.transcribe != .off || (note.origin != .imported && liveCaptions))
    }

    /// A per-job snapshot keeps settings changes from redirecting an in-flight request.
    func forWorkflow(_ flow: FileWorkflow) -> Preferences {
        var copy = self
        copy.processingWorkflow = workflow
        copy.compressAudio = flow.compress != .off
        copy.automaticallySummarize = flow.summarize
        copy.matchVoices = matchVoices && flow.canMatch
        copy.speakerSeparation = speakerSeparation && flow.separate
        return copy
    }
}
