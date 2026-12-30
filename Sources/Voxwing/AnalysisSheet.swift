import FinchEngine
import SwiftUI

struct AnalysisSheet: View {
    let app: Workspace
    let note: Meeting
    let transcribe: Bool
    @State private var choice: AnalysisChoice
    @State private var speech: Bool
    @State private var confirmed = false
    @State private var replace = false

    init(app: Workspace, note: Meeting, transcribe: Bool) {
        self.app = app
        self.note = note
        self.transcribe = transcribe
        var initial = AnalysisChoice(app.preferences, for: note)
        let suggestedSpeech = !initial.writer.supportsAudio
        if transcribe && suggestedSpeech { initial.writer = note.localOnly ? .localCompatible : .codex }
        if !transcribe && note.utterances.isEmpty {
            initial.includeNotes = !note.notes.trimmed.isEmpty
            initial.attachAudio = !note.tracks.isEmpty && initial.writer.supportsAudio
        }
        _choice = State(initialValue: initial)
        _speech = State(initialValue: transcribe && suggestedSpeech && (app.preferences.parakeet || app.speechStatus == .installed))
    }

    private var provider: Writer { choice.writer }
    private var endpoint: Endpoint { app.preferences.endpoints[provider.rawValue] ?? provider.defaultSettings }
    private var selectedModel: String { transcribe ? endpoint.transcriptionModel : endpoint.model }
    private var cloud: Bool { !speech && !provider.isLocal }
    private var needsReplacement: Bool { transcribe && (!note.utterances.isEmpty || !note.recap.isEmpty) }
    private var speechReady: Bool { app.preferences.parakeet ? app.installed.contains(.parakeet) : app.speechStatus == .installed }

    private var hasSpeech: Bool {
        let noise = note.noiseIDs
        return note.utterances.contains { !noise.contains($0.speaker) }
    }

    private var valid: Bool {
        if app.demo && (transcribe || provider != .extracts) { return false }
        if !transcribe && !choice.useModelTitle && choice.title != choice.originalTitle {
            guard !choice.title.trimmed.isEmpty, choice.title.trimmed.count <= 320 else { return false }
        }
        guard !cloud || confirmed, !needsReplacement || replace, !note.localOnly || !cloud else { return false }
        if speech { return speechReady }
        if provider == .apple && !ModelClient.appleAvailable { return false }
        if provider.supportsAudio && selectedModel.trimmed.isEmpty { return false }
        if provider.editableEndpoint && endpoint.baseURL.trimmed.isEmpty { return false }
        if transcribe || choice.mode == .audio { return !note.tracks.isEmpty }
        return hasSpeech || !note.notes.trimmed.isEmpty && (choice.includeNotes || provider == .extracts)
    }

    private var payload: String {
        if transcribe { return String(localized: "recorded audio from each track") }
        var values: [String] = []
        if choice.mode == .audio { values.append(String(localized: "recorded audio")) }
        if hasSpeech { values.append(String(localized: "transcript with speaker codes")) }
        if choice.includeNotes && !note.notes.trimmed.isEmpty { values.append(String(localized: "my notes")) }
        if choice.templateID.style == .custom || app.preferences.recapTemplates.isModified(choice.templateID) {
            values.append(String(localized: "the selected prompt"))
        }
        return values.formatted(.list(type: .and))
    }

    var body: some View {
        EditorSheet(title: transcribe ? String(localized: "Transcribe audio") : String(localized: "Summarize meeting"), icon: transcribe ? "waveform" : "sparkles",
                    action: transcribe ? String(localized: "Transcribe") : String(localized: "Summarize"), enabled: valid, width: 510, commit: submit) {
            if !transcribe { titleRow }
            if transcribe {
                Picker(String(localized: "Engine"), selection: $speech) {
                    Text(String(localized: "On-device speech")).tag(true)
                    Text(String(localized: "Audio model")).tag(false)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if speech {
                HStack {
                    Label(app.preferences.parakeet ? String(localized: "Parakeet multilingual") : String(format: String(localized: "Apple Speech · %@"), "\(app.preferences.locale)"),
                          systemImage: "waveform")
                    Spacer()
                    Button(String(localized: "Speech settings…")) { app.sheet = .settings(.models) }.buttonStyle(.link)
                }
                if !speechReady {
                    Text(String(localized: "This speech asset is unavailable. Use an audio model or choose an available language in Settings."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProviderPicker(writer: $choice.writer, localOnly: note.localOnly, audio: transcribe)
                HStack {
                    if provider.supportsAudio {
                        Text(selectedModel.nonEmpty ?? String(localized: "Choose a model in Settings")).lineLimit(1)
                            .font(.system(.callout, design: .monospaced))
                    } else if provider == .apple && !ModelClient.appleAvailable {
                        Text(String(localized: "Apple Intelligence is unavailable.")).foregroundStyle(.orange)
                    } else if provider == .extracts {
                        Text(String(localized: "Extract key passages without a model.")).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(String(localized: "Set up…")) { app.sheet = .settings(.intelligence) }.buttonStyle(.link)
                }
                if !transcribe && provider != .extracts {
                    RecapTemplatePicker(label: String(localized: "Summary style"), library: app.preferences.recapTemplates,
                                        selection: $choice.templateID)
                    if provider.supportsAudio && !note.tracks.isEmpty {
                        Toggle(String(localized: "Include audio with the transcript"), isOn: $choice.attachAudio)
                        if choice.attachAudio && endpoint.speech != nil {
                            Hint(String(localized: "Audio summaries go to the recap model. Use Transcribe to send audio to the separate speech model."))
                        }
                    }
                    if !note.notes.trimmed.isEmpty { Toggle(String(localized: "Include my notes"), isOn: $choice.includeNotes) }
                }
            }
            Divider()
            if app.demo && (transcribe || provider != .extracts) {
                Hint(String(localized: "The demo library uses local excerpts only."))
            }
            if cloud {
                VStack(alignment: .leading, spacing: 9) {
                    Label(String(localized: "Cloud request · ") + provider.title, systemImage: "cloud").font(.headline)
                    if provider == .compatible { Text(endpoint.baseURL).font(.caption).lineLimit(2) }
                    Text(String(localized: "The provider may retain data and charge for usage. Only share content you have permission to send."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Toggle(String(format: String(localized: "Send %@ to %@."), "\(payload)", "\(provider.title)"), isOn: $confirmed)
                        .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Label(provider == .localCompatible || provider == .ollama
                      ? String(localized: "Use only a trusted server that runs your model locally.") : String(localized: "Processed on this Mac."),
                      systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            if !transcribe && !note.noiseIDs.isEmpty {
                Hint(choice.mode == .audio
                     ? String(localized: "The transcript skips marked noise. The original audio still includes it.")
                     : String(localized: "Marked noise is excluded from the text recap."))
            }
            if !transcribe && !note.mixedIDs.isEmpty {
                Hint(String(localized: "Keep these turns in recaps. The model considers each turn in context."))
            }
            if !transcribe && !note.shortTurnIDs.isEmpty {
                Hint(String(localized: "Short turns are included. The model uses context to infer a speaker when possible."))
            }
            if needsReplacement {
                Toggle(String(localized: "Create a version with a new transcript and speakers. Keep the current version."), isOn: $replace)
                    .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
            } else if !transcribe && !note.recap.isEmpty {
                Text(String(localized: "You can restore the previous summary from the meeting menu."))
                    .foregroundStyle(.secondary).font(.callout)
            }
            if !transcribe && !hasSpeech && choice.mode != .audio && note.notes.trimmed.isEmpty {
                Text(String(localized: "Add notes, transcribe the audio, or choose a model that supports audio."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: choice.writer) { _, _ in confirmed = false; choice.attachAudio = false }
        .onChange(of: choice.includeNotes) { _, _ in confirmed = false }
        .onChange(of: choice.templateID) { _, _ in confirmed = false }
        .onChange(of: choice.attachAudio) { _, _ in confirmed = false }
        .onChange(of: speech) { _, _ in confirmed = false }
    }

    private var titleRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text(String(localized: "Meeting title")).font(.headline)
                Spacer()
                if provider != .extracts {
                    Toggle(String(localized: "Let the model title it"), isOn: $choice.automaticTitle)
                        .toggleStyle(.checkbox).fixedSize()
                }
            }
            TextField(String(localized: "Meeting title"), text: choice.useModelTitle ? .constant("") : $choice.title,
                      prompt: Text(choice.useModelTitle ? String(localized: "Based on meeting content") : String(localized: "Meeting title")))
                .textFieldStyle(.roundedBorder)
                .help(choice.useModelTitle ? String(localized: "Based on meeting content") : choice.title)
                .disabled(choice.useModelTitle)
            if !choice.useModelTitle && choice.title != choice.originalTitle &&
                (choice.title.trimmed.isEmpty || choice.title.trimmed.count > 320) {
                Text(String(localized: "Enter a title of 1 to 320 characters.")).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private func submit() {
        guard valid else { return }
        app.sheet = nil
        if transcribe { app.transcribe(note.id, with: speech ? nil : provider) }
        else { app.summarize(note.id, choice: choice) }
    }
}
