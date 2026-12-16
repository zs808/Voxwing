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

struct AstraImport: View {
    let app: Workspace
    let source: URL
    @State private var selected: Set<UUID> = []
    @State private var separate: Bool
    @State private var confirmed = false

    init(app: Workspace, source: URL) {
        self.app = app
        self.source = source
        _separate = State(initialValue: app.installed.contains(.speakers))
    }

    var body: some View {
        EditorSheet(title: String(localized: "Import and analyze with Astra…"), icon: "waveform", action: String(localized: "Send and analyze"),
                    enabled: confirmed && !app.screenLocked && !app.demo, width: 510, commit: submit) {
            VStack(alignment: .leading, spacing: 5) {
                Text(source.lastPathComponent).font(.headline).lineLimit(2).truncationMode(.middle)
                Text("Codex · gpt-6.3-astra · xhigh").font(.caption.monospaced())
            }
            Hint(String(localized: "Send audio in clips for transcription and speaker labels. The recap uses the transcript with speaker codes, without another audio upload. Usage charges may apply."))
            Toggle(String(localized: "Analyze the full track locally for speakers"), isOn: $separate)
                .disabled(!app.installed.contains(.speakers))
            if app.preferences.matchVoices {
                ReferencePicker(contacts: app.knownVoices, selection: $selected)
            }
            Toggle(String(localized: "I have permission to send this recording and any selected samples to Codex."), isOn: $confirmed)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: selected) { _, _ in confirmed = false }
        .onChange(of: app.knownVoices) { _, _ in selected = []; confirmed = false }
    }

    private func submit() {
        guard confirmed, !app.demo, !app.screenLocked else { return }
        var options = app.preferences
        options.writer = .codex
        options.endpoint.model = "gpt-6.3-astra"
        options.speakerSeparation = separate
        let people = app.knownVoices.filter { selected.contains($0.id) && $0.referenceMP3 != nil }
        guard people.count == selected.count, people.count <= 6, options.matchVoices || people.isEmpty else { return }
        app.sheet = nil
        app.importURLs([source], astra: options, references: people)
    }
}
