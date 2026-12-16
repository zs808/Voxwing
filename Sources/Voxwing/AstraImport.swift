import FinchEngine
import SwiftUI

struct ReferencePicker: View {
    let contacts: [KnownVoice]
    @Binding var selection: Set<UUID>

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
                    Hint(String(localized: "Each matching request sends these numbered audio samples to Codex. Their speech is audible. Select only with permission."))
                }
            }
        }
    }
}

struct ImportChoice {
    var useAstra = false {
        didSet {
            guard useAstra != oldValue else { return }
            selected = []
            confirmed = false
        }
    }
    var selected: Set<UUID> = [] {
        didSet { if selected != oldValue { confirmed = false } }
    }
    var separate = false
    var confirmed = false
    var canImport: Bool { !useAstra || confirmed }
}

struct ImportSheet: View {
    let app: Workspace
    let source: URL
    @State private var choice: ImportChoice

    init(app: Workspace, source: URL, useAstra: Bool = false) {
        self.app = app
        self.source = source
        _choice = State(initialValue: ImportChoice(useAstra: useAstra, separate: app.installed.contains(.speakers)))
    }

    var body: some View {
        EditorSheet(title: String(localized: "Import files"), icon: "square.and.arrow.down",
                    action: choice.useAstra ? String(localized: "Send and analyze") : String(localized: "Import"),
                    enabled: choice.canImport && !app.screenLocked && !app.demo, width: 510,
                    commit: { app.confirmImport(source, choice: choice) }) {
            Label(source.lastPathComponent, systemImage: "waveform")
                .lineLimit(1).truncationMode(.middle).help(source.lastPathComponent)
            Picker(String(localized: "Processing"), selection: $choice.useAstra) {
                Text(String(localized: "On this Mac")).tag(false)
                Text(verbatim: "Astra 6.3").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if choice.useAstra {
                astraOptions
            } else {
                Label(localEngine, systemImage: "lock.shield").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: app.knownVoices) { _, _ in choice.selected = []; choice.confirmed = false }
        .onChange(of: app.preferences.matchVoices) { _, _ in choice.selected = []; choice.confirmed = false }
    }

    private var localEngine: String {
        if app.preferences.parakeet {
            if app.installed.contains(.parakeet) { return String(localized: "Parakeet multilingual") }
        } else if app.speechStatus == .installed {
            return String(format: String(localized: "Apple Speech · %@"), app.preferences.locale)
        }
        return String(localized: "Save audio and choose an engine later")
    }

    @ViewBuilder private var astraOptions: some View {
        Toggle(String(localized: "Analyze the full track locally for speakers"), isOn: $choice.separate)
            .disabled(!app.installed.contains(.speakers))
        if app.preferences.matchVoices && app.knownVoices.contains(where: { $0.referenceMP3 != nil }) {
            ReferencePicker(contacts: app.knownVoices, selection: $choice.selected)
        }
        Divider()
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(String(localized: "Cloud request · ") + Writer.codex.title, systemImage: "cloud").font(.headline)
                Spacer()
                Text(verbatim: "gpt-6.3-astra · xhigh").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Hint(String(localized: "Send audio in clips for transcription and speaker labels. The recap uses the transcript with speaker codes, without another audio upload. Usage charges may apply."))
            Toggle(String(localized: "I have permission to send this recording and any selected samples to Codex."), isOn: $choice.confirmed)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
    }
}
