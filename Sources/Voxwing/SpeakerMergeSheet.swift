import FinchEngine
import SwiftUI

enum SpeakerMergeMethod { case local, astra }

enum SpeakerMergePlan {
    case local
    case astra(NotebookIntelligence)

    var status: String {
        switch self {
        case .local: String(localized: "Aligning speakers on this Mac")
        case .astra: String(localized: "Selecting voice samples")
        }
    }
}

/// Per-operation only. No preference or consent follows the user to the next meeting.
struct SpeakerMergeChoice {
    var method: SpeakerMergeMethod = .local {
        didSet { if method != oldValue { confirmed = false } }
    }
    var writer: Writer = .codex {
        didSet { if writer != oldValue { confirmed = false } }
    }
    var countText = "" {
        didSet { if countText != oldValue { confirmed = false } }
    }
    var speakerLimit: Int? { Int(countText.trimmed) }
    var validCount: Bool { countText.trimmed.isEmpty || (speakerLimit ?? 0) > 0 }
    var confirmed = false

    func allowed(localOnly: Bool, speakersInstalled: Bool) -> Bool {
        guard validCount else { return false }
        return switch method {
        case .local: speakersInstalled
        case .astra: !localOnly && confirmed && (writer == .codex || writer == .openAI)
        }
    }

    func plan(in settings: Preferences, localOnly: Bool, speakersInstalled: Bool) throws -> SpeakerMergePlan {
        guard allowed(localOnly: localOnly, speakersInstalled: speakersInstalled) else { throw IntelligenceFailure.privacy }
        switch method {
        case .local: return .local
        case .astra:
            var options = settings
            options.writer = writer
            guard options.endpoint.acceptsAudio else { throw ModelError.audioUnsupported }
            options.endpoint.speech = nil
            guard let config = try options.configuration() else { throw ModelError.missingModel }
            guard writer != .openAI || config.hasKey else { throw ModelError.invalidKey }
            return .astra(NotebookIntelligence(config: config, uploadKbps: options.uploadKbps))
        }
    }
}

struct SpeakerMergeSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var choice: SpeakerMergeChoice
    @State private var errorMessage: String?

    init(app: Workspace, note: Meeting, method: SpeakerMergeMethod = .local) {
        self.app = app
        self.note = note
        _choice = State(initialValue: SpeakerMergeChoice(method: method,
            writer: app.preferences.writer == .openAI ? .openAI : .codex))
    }

    private var installed: Bool { app.installed.contains(.speakers) }
    private var endpoint: Endpoint { app.preferences.endpoints[choice.writer.rawValue] ?? choice.writer.defaultSettings }
    private var ready: Bool {
        !app.demo && !app.screenLocked && app.busy[note.id] == nil && (choice.method == .local || endpoint.acceptsAudio) &&
            choice.allowed(localOnly: note.localOnly, speakersInstalled: installed)
    }

    var body: some View {
        EditorSheet(title: String(localized: "Align speakers across clips"), icon: "person.2",
                    action: choice.method == .local ? String(localized: "Merge on this Mac") : String(localized: "Send and merge"),
                    enabled: ready, width: 510, commit: submit) {
            Picker(String(localized: "Merge method"), selection: $choice.method) {
                Text(String(localized: "Local voice clustering")).tag(SpeakerMergeMethod.local)
                Text(String(localized: "Audio model")).tag(SpeakerMergeMethod.astra).disabled(note.localOnly)
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Text(String(localized: "Participants (optional)"))
                TextField(String(localized: "Auto"), text: $choice.countText)
                    .textFieldStyle(.roundedBorder).frame(width: 80)
                if !choice.validCount {
                    Text(String(localized: "Enter a positive whole number.")).font(.callout).foregroundStyle(.red)
                } else {
                    Text(String(localized: "Uncertain voices stay separate.")).font(.callout).foregroundStyle(.secondary)
                }
            }
            if choice.method == .local {
                Hint(installed
                     ? String(localized: "Compare voices across the full recording on this Mac. No audio is sent.")
                     : String(localized: "Install the speaker model in Settings → Speech to use local clustering."))
            } else if !note.localOnly {
                HStack {
                    Picker(String(localized: "Provider"), selection: $choice.writer) {
                        Text(verbatim: "Codex").tag(Writer.codex)
                        Text(verbatim: "OpenAI API").tag(Writer.openAI)
                    }.fixedSize()
                    Spacer()
                    Text(verbatim: endpoint.displayModel).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(endpoint.model)
                }
                if !endpoint.acceptsAudio { Hint(String(localized: "Choose a model with audio input in Intelligence.")) }
                Hint(String(localized: "The model compares up to 3.1 seconds of speech per anonymous label. Samples may repeat across batches. The transcript and voice contacts stay on this Mac. Usage charges may apply."))
                Toggle(String(format: String(localized: "I have permission to send these samples to %@."), choice.writer.title),
                       isOn: $choice.confirmed).toggleStyle(.checkbox)
            }
            if note.localOnly { Hint(String(localized: "Private meetings can only use local clustering.")) }
            Hint(String(localized: "Only speaker labels change. Text and timestamps stay intact. You can undo the last merge."))
            if note.previousTranscript != nil {
                Hint(String(localized: "A successful merge replaces the previous undo copy. Restore it first to compare both methods on the same transcript."))
            }
            if let errorMessage { Text(errorMessage).font(.callout).foregroundStyle(.red) }
        }
        .onChange(of: choice.writer) { errorMessage = nil }
        .onChange(of: endpoint) { _, _ in choice.confirmed = false }
        .onChange(of: choice.method) { errorMessage = nil }
        .onChange(of: note.localOnly) { choice = SpeakerMergeChoice() }
    }

    private func submit() {
        guard ready, case .mergeSpeakers(let id) = app.sheet, id == note.id, app.meeting(id) == note else { return }
        do {
            let plan = try choice.plan(in: app.preferences, localOnly: note.localOnly, speakersInstalled: installed)
            app.sheet = nil
            app.alignSpeakers(id, using: plan, speakerLimit: choice.speakerLimit)
        } catch { errorMessage = error.localizedDescription }
    }
}
