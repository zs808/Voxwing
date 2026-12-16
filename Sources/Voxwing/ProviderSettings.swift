import AppKit
import FinchEngine
import SwiftUI

struct ProviderSettings: View {
    @Bindable var app: Workspace
    @State private var key = ""
    @State private var hasKey = false
    @State private var models: [ModelDescriptor] = []
    @State private var loading: Task<Void, Never>?
    @State private var description = ""
    @State private var onlyAudio = false
    @State private var showList = false
    @State private var speechCatalog = false
    @State private var confirmRemove = false
    @State private var filter = ""
    @State private var address = ""
    private var provider: Writer { app.preferences.writer }
    private var changed: Bool { provider.editableEndpoint && app.preferences.endpoint.baseURL != address.trimmed }

    var body: some View {
        Section {
            ProviderPicker(writer: $app.preferences.writer)
            Hint(explanation)
            if provider.editableEndpoint { addressRow }
            if provider == .codex { codexRow }
            if provider.supportsKey { keyRow }
            if [.openAI, .openRouter, .localCompatible, .compatible].contains(provider) {
                Picker(String(localized: "API format"), selection: $app.preferences.endpoint.api) {
                    Text("Chat Completions").tag(ModelAPI.chatCompletions)
                    Text("Responses").tag(ModelAPI.responses)
                }
            }
            if provider.supportsAudio { modelRow }
            if provider.provider?.hasSpeechAPI == true { speechRow }
        }
        .onAppear { reset() }
        .onChange(of: provider) { _, _ in reset() }
        .onChange(of: app.preferences.endpoint.api) { _, _ in clearModels() }
        .onChange(of: app.preferences.endpoint.codexPath) { _, _ in clearModels() }
        .onDisappear { loading?.cancel(); key = "" }
        if provider != .extracts {
            Section(String(localized: "Summaries")) {
                Picker(String(localized: "Default template"), selection: $app.preferences.template) {
                    ForEach(NoteTemplate.allCases) { Text(NSLocalizedString($0.rawValue, comment: "")).tag($0) }
                }
                if app.preferences.template == .automatic {
                    Hint(String(localized: "The model chooses one of eight built-in templates while writing the summary."))
                } else if app.preferences.template == .custom {
                    EditorBox(text: $app.preferences.instructions, hint: String(localized: "What should your recaps focus on?"))
                }
                TextField(String(localized: "Output language"), text: $app.preferences.language, prompt: Text(String(localized: "Same as meeting")))
                Toggle(String(localized: "Automatically title new meetings"), isOn: $app.preferences.autoTitle)
                if app.preferences.autoTitle {
                    Hint(String(localized: "When summarizing, replace file names and default titles only. Keep custom and calendar titles."))
                }
            }
        }
        if provider.supportsAudio && provider != .ollama {
            Section(String(localized: "Recording transcription")) {
                Picker(String(localized: "Audio per request"), selection: $app.preferences.transcriptionSeconds) {
                    Text(String(format: String(localized: "%@ seconds"), "30")).tag(30)
                    Text(String(localized: "1 minute")).tag(60)
                    ForEach(provider == .codex ? [2, 3, 5, 15] : [2, 3, 5], id: \.self) { minutes in
                        Text(String(format: String(localized: "%@ minutes"), "\(minutes)")).tag(minutes * 60)
                    }
                }
                if provider == .codex {
                    if app.preferences.transcriptionSeconds == 900 {
                        let workflow = app.preferences.workflow
                        let imported = app.preferences.longClipsAvailable(for: workflow.imported)
                        let after = app.preferences.longClipsAvailable(for: workflow.after)
                        if !imported && !after {
                            Hint(String(localized: "15-minute clips require audio compression and LAME. Using 5 minutes for now."))
                        } else if !imported {
                            Hint(String(localized: "Compression is off for imports. Imported recordings use 5-minute clips."))
                        } else if !after {
                            Hint(String(localized: "Compression is off after recording. Recorded meetings use 5-minute clips."))
                        }
                    }
                    Toggle(String(localized: "Continue in pairs"), isOn: $app.preferences.continuePairs)
                    Hint(app.preferences.continuePairs
                         ? String(localized: "Two consecutive clips share context and speaker labels. Up to five pairs run at once. This can use more tokens.")
                         : String(localized: "Clips run independently. Speaker labels may change between clips."))
                } else {
                    Hint(String(localized: "Use shorter clips if the model has a smaller context or audio limit. Transcription may label voices separately in each clip."))
                }
            }
        }
    }

    private var explanation: String {
        switch provider {
        case .extracts: String(localized: "Keep original passages, questions and commitments. This works offline without an AI model.")
        case .apple: ModelClient.appleAvailable
            ? String(localized: "Use the built-in Apple Intelligence language model for text. Audio requires a transcript.")
            : String(localized: "Apple Intelligence is unavailable on this Mac. Check language and Apple Intelligence settings.")
        case .codex: String(localized: "Use a signed-in Codex CLI in an isolated session. Models that advertise audio can listen to recordings. Usage counts toward your ChatGPT limits.")
        case .openAI: String(localized: "Use your OpenAI API account. Choose the API format supported by your model. API billing applies.")
        case .openRouter: String(localized: "Use your OpenRouter account. Voxwing requests providers that deny data collection. Availability and charges vary.")
        case .ollama: String(localized: "Connect to an existing Ollama server on this Mac. Voxwing lists installed local models and never pulls a model. Audio requires a recent server and a model that advertises audio.")
        case .localCompatible: String(localized: "Connect to an existing OpenAI-compatible server on this Mac. Use a loopback address and trust the server to run locally. No models are downloaded.")
        case .compatible: String(localized: "Use an HTTPS OpenAI-compatible API root, including its version path. This is a cloud provider even if the server is on your own network.")
        }
    }

    private var addressRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                TextField(String(localized: "API root"), text: $address, prompt: Text(provider.defaultSettings.baseURL.nonEmpty ?? "https://example.com/v1"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { saveEndpoint() }
                Button(String(localized: "Apply"), action: saveEndpoint).disabled(!changed)
            }
            if changed { Hint(String(localized: "Apply the address to switch endpoints. Keys are stored separately per address.")) }
        }
    }

    private var codexRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Codex CLI")
                Text(app.preferences.endpoint.codexPath.nonEmpty ?? ModelClient.codexPath ?? String(localized: "Not found"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if !app.preferences.endpoint.codexPath.isEmpty { Button(String(localized: "Reset")) { app.preferences.endpoint.codexPath = "" } }
            Button(String(localized: "Choose…")) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.showsHiddenFiles = true
                panel.prompt = String(localized: "Select Codex")
                if panel.runModal() == .OK, let url = panel.url, FileManager.default.isExecutableFile(atPath: url.path) {
                    app.preferences.endpoint.codexPath = url.path
                }
            }
        }
    }

    private var keyRow: some View {
        HStack {
            SecureField(hasKey ? String(localized: "API key in Keychain") : (provider.editableEndpoint ? String(localized: "API key (optional)") : String(localized: "API key")), text: $key)
                .textFieldStyle(.roundedBorder).onSubmit { if !key.trimmed.isEmpty { saveKey(key) } }
            Button(String(localized: "Save")) { saveKey(key) }.disabled(key.trimmed.isEmpty)
            if hasKey { Button(String(localized: "Remove…")) { confirmRemove = true } }
        }
        .disabled(changed || app.demo || loading != nil)
        .confirmationDialog(String(localized: "Remove this endpoint’s API key from Keychain?"), isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(String(localized: "Remove key"), role: .destructive) { saveKey("") }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
    }

    private var modelRow: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                TextField(app.preferences.endpoint.speech == nil ? String(localized: "Model ID") : String(localized: "Recap model"), text: Binding(
                    get: { app.preferences.endpoint.model },
                    set: { app.preferences.endpoint.enterModel($0, catalog: speechCatalog ? [] : models) }),
                          prompt: Text(String(localized: "Enter a model ID")))
                    .textFieldStyle(.roundedBorder)
                if loading == nil {
                    Button(models.isEmpty || speechCatalog ? String(localized: "Load models") : String(localized: "Refresh")) { load(speech: false) }
                        .disabled(changed || !key.isEmpty || app.demo && provider != .openRouter)
                } else {
                    ProgressView().controlSize(.small)
                    Button(String(localized: "Cancel")) { clearModels() }
                }
            }
            if !models.isEmpty && !speechCatalog || app.preferences.endpoint.supportsAudio != nil {
                HStack {
                    if !models.isEmpty && !speechCatalog {
                        Button(String(format: String(localized: "Choose from %@ models…"), "\(models.count)")) { showList = true }.buttonStyle(.link)
                            .popover(isPresented: $showList) { modelList }
                    }
                    Spacer()
                    if let supports = app.preferences.endpoint.supportsAudio {
                        Label(supports ? String(localized: "Audio input") : String(localized: "Text only"), systemImage: supports ? "waveform" : "text.alignleft")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if !speechCatalog, let message = description.nonEmpty { Hint(message) }
            else if provider != .codex && provider != .ollama {
                Hint(String(localized: "Manual IDs work even when a catalog omits audio capability. Choose a model that accepts the selected format and returns text."))
            }
        }
    }

    @ViewBuilder private var speechRow: some View {
        Toggle(String(localized: "Use a separate transcription model"), isOn: Binding(get: {
            app.preferences.endpoint.speech != nil
        }, set: { enabled in
            clearModels()
            app.preferences.endpoint.speech = enabled ? SpeechAPI(model: "") : nil
        }))
        if let options = app.preferences.endpoint.speech {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    TextField(String(localized: "Speech model"), text: Binding(get: { app.preferences.endpoint.speech?.model ?? "" },
                        set: { app.preferences.endpoint.speech?.model = $0 }),
                        prompt: Text(provider == .openAI ? "gpt-transcribe" : String(localized: "Speech model ID")))
                        .textFieldStyle(.roundedBorder)
                    Button(String(localized: "Browse…")) { load(speech: true) }
                        .disabled(changed || !key.isEmpty || loading != nil || app.demo)
                        .popover(isPresented: Binding(get: { showList && speechCatalog }, set: { showList = $0 })) { modelList }
                }
                Picker(String(localized: "Speech output"), selection: Binding(get: { app.preferences.endpoint.speech?.output ?? .text },
                    set: { app.preferences.endpoint.speech?.output = $0 })) {
                    Text(String(localized: "Text")).tag(SpeechAPI.Output.text)
                    Text(String(localized: "Timestamps")).tag(SpeechAPI.Output.timed)
                    Text(String(localized: "Speaker labels")).tag(SpeechAPI.Output.speakers)
                }
                if speechCatalog, let message = description.nonEmpty { Hint(message) }
                Hint(String(localized: "Live and saved transcription use /audio/transcriptions on this provider. The main model handles summaries and questions."))
                if options.output == .text {
                    Hint(String(localized: "Text-only responses get the clip’s start time. Saved recordings use clips of up to 30 seconds."))
                } else {
                    Hint(String(localized: "Choose a model that supports the selected format. Speaker labels may cost extra and are independent across clips."))
                }
            }
        }
    }

    private var modelList: some View {
        VStack(spacing: 10) {
            TextField(String(localized: "Search models"), text: $filter).textFieldStyle(.roundedBorder)
            if !speechCatalog {
                Toggle(String(localized: "Only models marked for audio"), isOn: $onlyAudio).frame(maxWidth: .infinity, alignment: .leading)
            } else if provider != .openRouter {
                Hint(String(localized: "This server may list all models. Choose one that supports speech-to-text."))
            }
            Divider()
            let visible = models.filter {
                (!onlyAudio || $0.supportsAudio == true) && (filter.isEmpty || ($0.name + " " + $0.id).localizedStandardContains(filter))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(visible) { model in
                        Button {
                            if speechCatalog { app.preferences.endpoint.speech?.model = model.id }
                            else { app.preferences.endpoint.select(model) }
                            showList = false
                        } label: {
                            HStack {
                                let selected = speechCatalog ? app.preferences.endpoint.speech?.model : app.preferences.endpoint.model
                                Image(systemName: model.id == selected ? "checkmark" : "circle")
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.name).fontWeight(.medium).lineLimit(1)
                                    if model.name != model.id { Text(model.id).foregroundStyle(.secondary).font(.caption).lineLimit(1) }
                                }
                                Spacer()
                                if model.supportsAudio == true { Image(systemName: "waveform").foregroundStyle(.teal).help(String(localized: "Audio input")) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if visible.isEmpty { Hint(String(localized: "No matching models. Some providers leave audio capability unspecified.")) }
                }
            }
        }.padding(16).frame(width: 350, height: 330)
    }

    private func reset() {
        clearModels()
        address = app.preferences.endpoint.baseURL
        key = ""
        hasKey = false
        if provider.supportsKey && !app.demo {
            do { hasKey = try !SecureStore.readString(app.preferences.keyAccount).isEmpty }
            catch { app.report(error) }
        }
    }

    private func saveEndpoint() {
        do {
            try ModelConfiguration.validateEndpoint(address.trimmed, local: provider.isLocal)
            app.preferences.endpoint.baseURL = address.trimmed
            reset()
        } catch { app.report(error) }
    }

    private func saveKey(_ value: String) {
        guard !changed, !app.demo else { return }
        do {
            try SecureStore.setString(value.trimmed, account: app.preferences.keyAccount)
            key = ""
            hasKey = !value.trimmed.isEmpty
            clearModels()
            app.notify(hasKey ? String(localized: "API key saved") : String(localized: "API key removed"))
        } catch { app.report(error) }
    }

    private func clearModels() {
        loading?.cancel()
        loading = nil
        models = []
        showList = false
        speechCatalog = false
        filter = ""
        description = ""
        onlyAudio = false
    }

    private func load(speech: Bool) {
        clearModels()
        speechCatalog = speech
        loading = Task {
            defer { if !Task.isCancelled { loading = nil } }
            do {
                let config: ModelConfiguration
                if provider == .openRouter {
                    config = ModelConfiguration(provider: .openRouter)
                } else {
                    guard !app.demo, let saved = try app.preferences.configuration() else { return }
                    config = saved
                }
                let client = ModelClient(configuration: config)
                let list = speech ? try await client.speechModels() : try await client.models()
                try Task.checkCancellation()
                models = list
                if !speech, let match = list.first(where: { $0.id == app.preferences.endpoint.model }) {
                    app.preferences.endpoint.select(match)
                }
                if list.isEmpty { description = String(localized: "No eligible models were returned. You can enter a model ID manually.") }
                else { showList = true }
            } catch {
                if !Task.isCancelled { description = error.localizedDescription }
            }
        }
    }
}
