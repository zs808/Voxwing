import FinchEngine
import SwiftUI

struct SheetView: View {
    let app: Workspace
    let item: Presentation

    @ViewBuilder var body: some View {
        switch item {
        case .importRecording(let url): ImportSheet(app: app, source: url)
        case .mergeSpeakers(let id):
            if let note = app.meeting(id) { SpeakerMergeSheet(app: app, note: note) } else { missing }
        case .settings(let page): SettingsPanel(app: app, page: page)
        case .paste: PasteSheet(app: app)
        case .capture: CaptureSheet(app: app)
        case .speaker(let id, let who):
            if let note = app.meeting(id), let speaker = note.speaker(who) {
                SpeakerSheet(app: app, note: note, speaker: speaker)
            } else { missing }
        case .editLine(let id, let line):
            if let note = app.meeting(id), let phrase = note.utterances.first(where: { $0.id == line }) {
                LineSheet(app: app, note: note, phrase: phrase)
            } else { missing }
        case .organize(let id):
            if let note = app.meeting(id) { OrganizeSheet(app: app, note: note) } else { missing }
        case .editItem(let id, let item):
            if let note = app.meeting(id) { ItemSheet(app: app, note: note, itemID: item) } else { missing }
        case .editRecap(let id):
            if let note = app.meeting(id) { OverviewSheet(app: app, note: note) } else { missing }
        case .recap(let id):
            if let note = app.meeting(id) { AnalysisSheet(app: app, note: note, transcribe: false) } else { missing }
        case .transcribe(let id):
            if let note = app.meeting(id) { AnalysisSheet(app: app, note: note, transcribe: true) } else { missing }
        }
    }

    private var missing: some View {
        VStack {
            Text(String(localized: "This item is no longer available."))
            Button(String(localized: "Close")) { app.sheet = nil }
        }.padding(24)
    }
}

struct EditorSheet<Content: View>: View {
    let title: String
    let icon: String
    var action = String(localized: "Save")
    var enabled = true
    var width: CGFloat = 490
    var commit: () -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Label(title, systemImage: icon).font(.title2.weight(.semibold))
            content()
            Divider()
            HStack {
                Spacer()
                Button { dismiss() } label: { buttonTitle(String(localized: "Cancel")) }
                    .buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button(action: commit) { buttonTitle(action, active: enabled) }
                    .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                    .disabled(!enabled)
                    .opacity(!enabled && colorScheme == .light ? 0.58 : 1)
            }.controlSize(.large)
        }.padding(24).frame(width: width)
    }

    @ViewBuilder private func buttonTitle(_ title: String, active: Bool = true) -> some View {
        if colorScheme == .dark {
            Text(title).foregroundStyle(.white.opacity(active ? 1 : 0.55))
        } else {
            Text(title)
        }
    }
}

struct EditorBox: View {
    @Binding var text: String
    let hint: String
    var height: CGFloat = 112
    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty { Text(hint).foregroundStyle(.tertiary).padding(.leading, 5) }
            TextEditor(text: $text).font(.body).scrollContentBackground(.hidden).accessibilityLabel(hint)
        }
        .padding(9).frame(height: height)
        .background(.background, in: .rect(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(.quaternary))
    }
}

private struct PasteSheet: View {
    let app: Workspace
    @State private var title = ""
    @State private var text = ""
    @State private var format = "txt"

    var body: some View {
        EditorSheet(title: String(localized: "Paste a transcript"), icon: "doc.on.clipboard", action: String(localized: "Import"),
                    enabled: !text.trimmed.isEmpty, width: 540, commit: save) {
            TextField(String(localized: "Meeting title"), text: $title).textFieldStyle(.roundedBorder)
            Picker(String(localized: "Format"), selection: $format) {
                Text(String(localized: "Plain text")).tag("txt")
                Text("WebVTT").tag("vtt")
                Text("SubRip").tag("srt")
            }.pickerStyle(.segmented).labelsHidden()
            EditorBox(text: $text, hint: String(localized: "Maya: I’ll send the build tomorrow.\nJules: Great, I’ll test it."), height: 224)
            Text(String(localized: "Use one line per speaker. Plain text also accepts timestamps like [02:15].")).foregroundStyle(.secondary)
        }
    }

    private func save() {
        do {
            try app.importText(text, title: title, type: format)
            app.sheet = nil
        } catch { app.report(error) }
    }
}

private struct CaptureSheet: View {
    let app: Workspace
    @State private var source: String
    @State private var mic = true
    @State private var title: String
    @State private var event: CalendarMeeting?
    @State private var consent = false
    @State private var local = false
    @State private var choice: CaptureChoice
    private static let room = "#room"
    private static let system = "#mac"

    init(app: Workspace) {
        self.app = app
        _source = State(initialValue: app.pendingApp?.id ?? Self.room)
        _event = State(initialValue: app.pendingCalendar)
        _title = State(initialValue: app.pendingCalendar?.title ?? "")
        _choice = State(initialValue: CaptureChoice(writer: app.preferences.writer.supportsAudio ? app.preferences.writer : .codex))
    }

    private var chosen: AudioApplication? { app.applications.first { $0.id == source } }
    private var endpoint: Endpoint { app.preferences.endpoints[choice.writer.rawValue] ?? choice.writer.defaultSettings }
    private var speechReady: Bool { app.preferences.parakeet ? app.installed.contains(.parakeet) : app.speechStatus == .installed }
    private var canStart: Bool {
        guard consent, (source == Self.room || source == Self.system || chosen != nil), app.session == nil else { return false }
        if choice.mode == .device { return true }
        if choice.mode != .recap && endpoint.transcriptionModel.nonEmpty == nil { return false }
        guard choice.writer.isLocal || (!local && choice.confirmed), endpoint.model.nonEmpty != nil,
              !choice.writer.editableEndpoint || endpoint.baseURL.nonEmpty != nil else { return false }
        return choice.mode != .recap || speechReady
    }
    private var sourceInfo: String {
        if source == Self.room { return String(localized: "Only the default microphone will be recorded.") }
        if source == Self.system { return String(localized: "This captures all other Mac audio, including notifications and other conversations.") }
        if chosen == nil { return String(localized: "The selected app is no longer available. Start audio in the app or choose another source.") }
        return String(localized: "Voxwing will capture the whole app, including other tabs playing audio.")
    }

    var body: some View {
        EditorSheet(title: String(localized: "New recording"), icon: "record.circle", action: String(localized: "Start recording"),
                    enabled: canStart, width: 534, commit: start) {
            TextField(String(localized: "Meeting title (optional)"), text: $title).textFieldStyle(.roundedBorder).controlSize(.large)
            if !app.events.isEmpty {
                Picker(String(localized: "Calendar"), selection: $event) {
                    Text(String(localized: "No event")).tag(CalendarMeeting?.none)
                    ForEach(app.events) { e in Text(e.title).tag(Optional(e)) }
                }.onChange(of: event) { before, after in
                    if title.isEmpty || title == before?.title { title = after?.title ?? "" }
                }
            }
            VStack(alignment: .leading, spacing: 9) {
                Picker(String(localized: "Source"), selection: $source) {
                    Label(String(localized: "In person · microphone only"), systemImage: "mic").tag(Self.room)
                    Label(String(localized: "All Mac audio"), systemImage: "speaker.wave.2").tag(Self.system)
                    if !app.applications.isEmpty {
                        Divider()
                        ForEach(app.applications) { audio in
                            Text(audio.name + (audio.hasOutput ? String(localized: " · playing") : "")).tag(audio.id)
                        }
                    }
                    if chosen == nil && source != Self.room && source != Self.system {
                        Text(String(localized: "Unavailable app")).tag(source)
                    }
                }
                Text(sourceInfo).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if source != Self.room {
                    Toggle(String(localized: "Also record my microphone"), isOn: $mic).toggleStyle(.checkbox)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Picker(String(localized: "Processing"), selection: $choice.mode) {
                        ForEach(CaptureMode.allCases, id: \.self) { Text(NSLocalizedString($0.rawValue, comment: "")).tag($0) }
                    }
                    Toggle(String(localized: "Private"), isOn: $local).toggleStyle(.checkbox)
                        .help(String(localized: "Block cloud requests and agent access for this meeting."))
                }
                if choice.mode == .device {
                    let live = app.preferences.liveCaptions && app.speechStatus == .installed
                    Label(live ? String(format: String(localized: "Live captions · %@"), "\(app.preferences.locale)")
                          : speechReady ? String(localized: "Transcribe locally after recording") : String(localized: "Save audio and choose an engine later"),
                          systemImage: live ? "waveform" : "lock.shield")
                    Text(String(localized: "No cloud requests. Private meetings also block later cloud processing and agent access."))
                        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else {
                    processing
                }
            }
            Toggle(String(localized: "Everyone has agreed to be recorded."), isOn: $consent).toggleStyle(.checkbox).fontWeight(.medium)
        }
        .onChange(of: local) { _, flag in
            if flag && !choice.writer.isLocal { choice.writer = .localCompatible; choice.mode = .device }
            choice.confirmed = false
        }
        .onChange(of: choice.mode) { _, _ in choice.confirmed = false; choice.refine = false; choice.referenceIDs = [] }
        .onChange(of: choice.writer) { _, _ in choice.confirmed = false; choice.referenceIDs = [] }
        .onChange(of: choice.referenceIDs) { _, _ in choice.confirmed = false }
        .onChange(of: app.knownVoices) { _, _ in choice.confirmed = false; choice.referenceIDs = [] }
        .onChange(of: choice.refine) { _, _ in choice.confirmed = false }
        .onChange(of: source) { _, _ in consent = false; choice.confirmed = false }
        .onChange(of: mic) { _, _ in choice.confirmed = false }
        .onDisappear { app.pendingCalendar = nil; app.pendingApp = nil }
    }

    @ViewBuilder private var processing: some View {
        HStack {
            ProviderPicker(writer: $choice.writer, localOnly: local, audio: true)
            Text(endpoint.model.nonEmpty ?? String(localized: "No model selected")).font(.system(.caption, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).help(endpoint.model)
            Button(String(localized: "Set up…")) { app.sheet = .settings(.intelligence) }.buttonStyle(.link)
        }
        if choice.writer.editableEndpoint { Text(endpoint.baseURL).font(.caption).lineLimit(2) }
        if choice.mode != .recap, let speech = endpoint.speech {
            Text(String(localized: "Speech model · ") + (speech.model.nonEmpty ?? String(localized: "Choose a model in Settings")))
                .font(.caption).lineLimit(1).truncationMode(.middle)
        }
        if choice.writer == .codex && endpoint.model == "gpt-6.3-astra" && choice.mode != .recap {
            if app.preferences.matchVoices {
                ReferencePicker(contacts: app.knownVoices, selection: $choice.referenceIDs)
            }
            if choice.mode == .live && !choice.refine {
                Hint(String(localized: "Astra uses xhigh. After recording, unresolved speakers trigger local full-track analysis. The recap reuses the live text."))
            } else {
                Hint(String(localized: "Astra uses xhigh. Unresolved speakers trigger local full-track analysis after recording."))
            }
        }
        if choice.mode == .live {
            Toggle(String(localized: "Send the tracks again after recording to refine speech and speakers"), isOn: $choice.refine)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
        if choice.mode == .recap && !speechReady {
            Text(String(localized: "No local speech engine is ready. Choose audio processing or enable speech in Settings."))
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        let payload = switch choice.mode {
        case .live: String(localized: "Short audio clips from each track as you speak, then the transcript for a recap.")
        case .after: String(localized: "Each recorded track after you stop, then the transcript for a recap.")
        case .recap: String(localized: "Only the transcript after you stop. Audio stays here.")
        case .device: ""
        }
        let terms = choice.writer.isLocal ? String(localized: "Use a trusted local server.") : String(localized: "Usage limits, retention and charges may apply.")
        Text(payload + " " + terms).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !choice.writer.isLocal {
            Toggle(String(format: String(localized: "Allow these requests to %@ for this recording."), "\(choice.writer.title)"), isOn: $choice.confirmed)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func start() {
        guard canStart else { return }
        let target: AudioTarget
        switch source {
        case Self.room: target = .none
        case Self.system: target = .systemWide
        default:
            guard let chosen else { return }
            target = .application(chosen)
        }
        app.sheet = nil
        app.startRecording(target: target, microphone: source == Self.room || mic, title: title, event: event,
                           localOnly: local, followCall: app.preferences.detectMeetings && app.preferences.finishedSetup
                           && chosen?.hasInput == true && chosen?.hasOutput == true, choice: choice)
    }
}

struct OrganizeSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var title: String
    @State private var tags: String
    @State private var local: Bool
    @State private var share: Bool

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        _title = State(initialValue: note.title)
        _tags = State(initialValue: note.tags.joined(separator: ", "))
        _local = State(initialValue: note.localOnly)
        _share = State(initialValue: note.shareWithAgents)
    }

    var body: some View {
        EditorSheet(title: String(localized: "Meeting details"), icon: "slider.horizontal.3", enabled: !title.trimmed.isEmpty, commit: save) {
            VStack(alignment: .leading) {
                Text(String(localized: "Title")).font(.headline)
                TextField(String(localized: "Meeting title"), text: $title).textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading) {
                Text(String(localized: "Tags")).font(.headline)
                TextField(String(localized: "Separate tags with commas"), text: $tags).textFieldStyle(.roundedBorder)
            }
            Toggle(String(localized: "Private meeting"), isOn: $local).toggleStyle(.switch).onChange(of: local) { _, flag in if flag { share = false } }
            Text(String(localized: "Block cloud requests and agent access for this meeting. Changing this can stop pending work. It can’t recall data already sent."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(String(localized: "Allow local agents to read this meeting"), isOn: $share)
                .toggleStyle(.switch).disabled(local || !app.preferences.agentAccess && !share)
            Text(app.preferences.agentAccess
                 ? String(localized: "When shared, local processes under your account can request this summary, transcript and notes.")
                 : String(localized: "Agent access is off in Settings.")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        let labels = tags.split(separator: ",").compactMap { String($0.prefix(50)).nonEmpty }
        app.setPrivacy(note.id, local: local, share: share)
        app.change(note.id) {
            $0.title = String(title.trimmed.prefix(320))
            $0.tags = Array(Set(labels)).sorted()
        }
        app.sheet = nil
    }
}
