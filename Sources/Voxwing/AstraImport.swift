import FinchEngine
import SwiftUI

struct ReferencePicker: View {
    let contacts: [KnownVoice]
    @Binding var selection: Set<UUID>
    let provider: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            let available = contacts.filter { $0.referenceMP3 != nil }
            if !available.isEmpty {
                Menu {
                    ForEach(available) { person in
                        Toggle(person.displayName, isOn: Binding(get: { selection.contains(person.id) }, set: { selected in
                            if selected { selection.insert(person.id) }
                            else { selection.remove(person.id) }
                        })).disabled(selection.count >= 6 && !selection.contains(person.id))
                    }
                } label: {
                    Label(String(localized: "Optional voice references"), systemImage: "person.wave.2")
                }
                if !selection.isEmpty {
                    Text(available.filter { selection.contains($0.id) }.map(\.displayName).joined(separator: "、"))
                        .font(.callout).lineLimit(2)
                    Hint(String(format: String(localized: "Each clip sends these numbered voice samples to %@. The audio is audible."), provider))
                }
            }
        }
    }
}

struct ImportChoice {
    enum Source { case local, codex, openAI }
    var source: Source = .local {
        didSet {
            guard source != oldValue else { return }
            selected = []
            apiRecap = false
            if merge == .astra { merge = nil }
            confirmed = false
        }
    }
    var apiRecap = false {
        didSet { if apiRecap != oldValue { confirmed = false } }
    }
    var selected: Set<UUID> = [] {
        didSet { if selected != oldValue { confirmed = false } }
    }
    var merge: SpeakerMergeMethod? {
        didSet { if merge != oldValue { confirmed = false } }
    }
    var confirmed = false
    var participants = MeetingParticipants()
    var usesAPI: Bool { source == .openAI || apiRecap }
    var sendsData: Bool { source != .local || apiRecap }
    var canImport: Bool {
        (source != .local || selected.isEmpty) && (source != .local || merge != .astra) && (!sendsData || confirmed)
    }

    func supportsComparison(_ endpoint: Endpoint) -> Bool {
        source != .local && endpoint.acceptsAudio
    }

    /// Resolve both providers before copying or sending the recording. Never
    /// switch a failed API request over to the user's ChatGPT allowance.
    func plan(in settings: Preferences, contacts: [KnownVoice], speakersInstalled: Bool) throws -> ImportPlan? {
        guard canImport else { throw IntelligenceFailure.privacy }
        guard sendsData else { return nil }
        let flow = settings.workflow.imported
        let roster = participants.candidates(contacts)
        guard flow.transcribe != .off, !apiRecap || flow.summarize,
              (flow.separate || merge == nil), (flow.canMatch || selected.isEmpty),
              selected.isSubset(of: roster.map(\.id))
        else { throw IntelligenceFailure.privacy }
        var options = settings.forWorkflow(flow)
        if source == .codex {
            options.writer = .codex
        }
        if source == .openAI { options.writer = .openAI }
        if source != .local {
            guard merge != .local || speakersInstalled else { throw Workspace.WorkflowError.edited }
            guard merge != .astra || supportsComparison(options.endpoint) else { throw ModelError.audioUnsupported }
            options.speakerSeparation = merge == .local
        }
        let choice = CaptureChoice(mode: source == .local ? .recap : .after,
                                   writer: source == .codex ? .codex : .openAI,
                                   confirmed: confirmed, referenceIDs: selected)
        guard let primary = try choice.plan(in: options, localOnly: false, contacts: contacts)
        else { throw IntelligenceFailure.privacy }
        let alignment: SpeakerMergePlan? = switch (source, merge) {
        case (.local, _), (_, nil): nil
        case (_, .local): .local
        case (_, .astra): .astra(primary.engine)
        }
        if source == .codex && apiRecap {
            let summary = CaptureChoice(mode: .recap, writer: .openAI, confirmed: confirmed)
            guard let api = try summary.plan(in: settings, localOnly: false) else { throw ModelError.missingModel }
            return ImportPlan(primary: primary, recap: api.engine, alignment: alignment)
        }
        return ImportPlan(primary: primary, recap: primary.engine, alignment: alignment)
    }
}

struct ImportPlan {
    let primary: CapturePlan
    let recap: NotebookIntelligence
    let alignment: SpeakerMergePlan?
}

struct ImportSheet: View {
    let app: Workspace
    let source: URL
    @State private var choice: ImportChoice
    @State private var hasKey = false
    @State private var key = ""
    @State private var keyError: String?

    init(app: Workspace, source: URL, processing: ImportChoice.Source? = nil, merge: SpeakerMergeMethod? = nil) {
        self.app = app
        self.source = source
        let defaults = app.preferences.workflow.imported
        let preferred: ImportChoice.Source = switch defaults.engine {
        case .device: .local
        case .codex: .codex
        case .openAI: .openAI
        }
        var initial = ImportChoice(source: defaults.transcribe == .off ? .local : processing ?? preferred)
        let provider: Writer = initial.source == .codex ? .codex : .openAI
        let endpoint = app.preferences.endpoints[provider.rawValue] ?? provider.defaultSettings
        if initial.source != .local && defaults.separate {
            initial.merge = merge ?? defaults.merge.method(installed: app.installed.contains(.speakers),
                                                          supportsAstra: initial.supportsComparison(endpoint))
        }
        _choice = State(initialValue: initial)
    }

    private var flow: FileWorkflow { app.preferences.workflow.imported }
    private var roster: [KnownVoice] { choice.participants.candidates(app.knownVoices) }
    private var selectedEndpoint: Endpoint {
        let provider: Writer = choice.source == .codex ? .codex : .openAI
        return app.preferences.endpoints[provider.rawValue] ?? provider.defaultSettings
    }

    private var apiSettings: Preferences {
        var options = app.preferences
        options.writer = .openAI
        return options
    }

    private var localAvailable: Bool {
        app.preferences.parakeet ? app.installed.contains(.parakeet) : app.speechStatus == .installed
    }

    private var ready: Bool {
        guard choice.canImport, !app.screenLocked, !app.demo else { return false }
        if choice.source != .local && choice.merge == .local && !app.installed.contains(.speakers) { return false }
        if choice.source != .local && !selectedEndpoint.canTranscribe { return false }
        if choice.merge == .astra && !choice.supportsComparison(selectedEndpoint) { return false }
        guard choice.usesAPI else { return true }
        return hasKey && apiSettings.endpoint.model.nonEmpty != nil &&
            (choice.source != .openAI || apiSettings.endpoint.transcriptionModel.nonEmpty != nil) &&
            (choice.source != .local || localAvailable)
    }

    var body: some View {
        EditorSheet(title: String(localized: "Import files"), icon: "square.and.arrow.down",
                    action: choice.sendsData ? String(localized: "Send and analyze") : String(localized: "Import"),
                    enabled: ready, width: 510,
                    commit: { app.confirmImport(source, choice: choice) }) {
            Label(source.lastPathComponent, systemImage: "waveform")
                .lineLimit(1).truncationMode(.middle).help(source.lastPathComponent)
            if flow.transcribe != .off {
                Picker(String(localized: "Processing"), selection: $choice.source) {
                    Text(String(localized: "On this Mac")).tag(ImportChoice.Source.local)
                    Text(verbatim: "Codex").tag(ImportChoice.Source.codex)
                    Text(verbatim: "OpenAI API").tag(ImportChoice.Source.openAI)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if choice.source == .local {
                Label(localEngine, systemImage: "lock.shield").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if flow.separate {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "Align speakers across clips")).font(.callout.weight(.medium))
                    Picker(String(localized: "Merge method"), selection: $choice.merge) {
                        Text(String(localized: "Skip merging")).tag(SpeakerMergeMethod?.none)
                        Text(String(localized: "Local voice clustering")).tag(Optional(SpeakerMergeMethod.local))
                            .disabled(!app.installed.contains(.speakers))
                        Text(String(localized: "Audio model")).tag(Optional(SpeakerMergeMethod.astra))
                            .disabled(!choice.supportsComparison(selectedEndpoint))
                    }.pickerStyle(.segmented).labelsHidden()
                    if choice.merge == .astra {
                        Hint(String(localized: "The selected model compares short voice samples in separate requests. Local clustering stays off."))
                    }
                }
            }
            if flow.separate && flow.transcribe != .off {
                ParticipantPicker(contacts: app.knownVoices, participants: $choice.participants)
                if choice.source != .local && flow.canMatch && app.preferences.matchVoices &&
                    selectedEndpoint.acceptsAudio && selectedEndpoint.speech == nil {
                    ReferencePicker(contacts: roster, selection: $choice.selected,
                                    provider: choice.source == .codex ? "Codex" : "OpenAI API")
                }
            }
            if flow.summarize && flow.transcribe != .off && (choice.source == .codex || (choice.source == .local && localAvailable)) {
                Toggle(String(localized: "Use OpenAI API for the recap only"), isOn: $choice.apiRecap)
            }
            if choice.sendsData {
                Divider()
                cloudOptions
            }
        }
        .onChange(of: apiSettings.endpoint) { _, _ in choice.confirmed = false }
        .onChange(of: flow) { _, _ in
            choice.confirmed = false
            choice.selected = []
            if !flow.separate || flow.transcribe == .off { choice.participants = .init() }
            if !flow.separate { choice.merge = nil }
            if flow.transcribe == .off { choice.source = .local }
            if flow.transcribe == .off || !flow.summarize { choice.apiRecap = false }
        }
        .onChange(of: selectedEndpoint) { _, _ in choice.confirmed = false; choice.selected = [] }
        .onChange(of: choice.participants) { _, _ in
            choice.selected.formIntersection(roster.map(\.id))
        }
        .onChange(of: choice.source) { _, value in
            choice.merge = value == .local || !flow.separate ? nil : flow.merge.method(
                installed: app.installed.contains(.speakers), supportsAstra: choice.supportsComparison(selectedEndpoint))
        }
        .onChange(of: localAvailable) { _, available in
            if !available && choice.source == .local { choice.apiRecap = false }
        }
        .task(id: choice.usesAPI) {
            hasKey = false
            key = ""
            keyError = nil
            guard choice.usesAPI, !app.demo, !app.screenLocked else { return }
            do { hasKey = try !SecureStore.readString(apiSettings.keyAccount).isEmpty }
            catch { keyError = error.localizedDescription }
        }
        .onDisappear { key = "" }
        .onChange(of: app.knownVoices) { _, _ in choice.selected = []; choice.confirmed = false }
        .onChange(of: app.preferences.matchVoices) { _, _ in choice.selected = []; choice.confirmed = false }
    }

    private var localEngine: String {
        if flow.transcribe == .off { return String(localized: "Save audio without transcription") }
        if app.preferences.parakeet {
            if app.installed.contains(.parakeet) { return String(localized: "Parakeet multilingual") }
        } else if app.speechStatus == .installed {
            return String(format: String(localized: "Apple Speech · %@"), app.preferences.locale)
        }
        return String(localized: "Save audio and choose an engine later")
    }

    private var consent: String {
        if choice.source == .openAI && !choice.selected.isEmpty {
            return String(localized: "Send this recording and selected reference audio to the OpenAI API for processing.")
        }
        if !flow.summarize && choice.source == .openAI {
            return String(localized: "I have permission to send this audio to the OpenAI API.")
        }
        return switch choice.source {
        case .local: String(localized: "I have permission to send the transcript to the OpenAI API.")
        case .openAI: String(localized: "I have permission to send this recording and its transcript to the OpenAI API.")
        case .codex: choice.apiRecap
            ? String(localized: "I can send audio and selected samples to Codex and the transcript to the OpenAI API.")
            : String(localized: "I have permission to send this recording and any selected samples to Codex.")
        }
    }

    private var cloudOptions: some View {
        VStack(alignment: .leading, spacing: 9) {
            if choice.source == .codex { modelLabel("Codex", model: selectedEndpoint.displayModel) }
            if choice.source != .local && !selectedEndpoint.canTranscribe {
                Hint(String(localized: "Choose a model with audio input in Intelligence."))
            }
            if choice.usesAPI {
                let endpoint = apiSettings.endpoint
                if choice.source == .openAI, let speech = endpoint.speech {
                    modelLabel(String(localized: "Speech model"), model: speech.model)
                }
                modelLabel("OpenAI API", model: endpoint.displayModel)
                if !hasKey { saveKeyRow }
                Hint(!flow.summarize ? String(localized: "Audio is sent for transcription. No recap will be requested.")
                     : choice.source == .openAI
                     ? String(localized: "The API transcribes audio clips and summarizes the transcript. API charges may apply after credits run out.")
                     : String(localized: "Only the transcript goes to the OpenAI API for the recap. API charges may apply after credits run out."))
            } else {
                Hint(flow.summarize
                    ? String(localized: "Send audio in clips for transcription and speaker labels. The recap uses the transcript with speaker codes, without another audio upload. Usage charges may apply.")
                    : String(localized: "Audio is sent for transcription. No recap will be requested."))
            }
            Toggle(consent, isOn: $choice.confirmed)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func modelLabel(_ title: String, model: String) -> some View {
        HStack {
            Label(title, systemImage: "cloud").font(.headline)
            Spacer()
            Text(verbatim: model)
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).help(model)
        }
    }

    @ViewBuilder private var saveKeyRow: some View {
        HStack {
            SecureField(String(localized: "OpenAI API key"), text: $key).textFieldStyle(.roundedBorder)
            Button(String(localized: "Save to Keychain")) {
                guard !app.demo, !app.screenLocked, !key.trimmed.isEmpty else { return }
                do {
                    try SecureStore.setString(key.trimmed, account: apiSettings.keyAccount)
                    key = ""
                    hasKey = true
                } catch { keyError = error.localizedDescription }
            }.buttonStyle(.bordered).disabled(key.trimmed.isEmpty || app.demo || app.screenLocked)
        }
        if let keyError { Hint(keyError) }
    }
}
