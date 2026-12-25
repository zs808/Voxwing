import FinchEngine
import SwiftUI

struct SheetView: View {
    let app: Workspace
    let item: Presentation

    @ViewBuilder var body: some View {
        switch item {
        case .organizeLibrary: LibraryOrganizerSheet(app: app)
        case .classifyMeeting(let id):
            if let note = app.meeting(id) { ClassificationSheet(app: app, note: note) } else { missing }
        case .requestDetails(let id):
            if app.meeting(id) != nil { RequestDetailsSheet(app: app, id: id) } else { missing }
        case .importRecording(let url): ImportSheet(app: app, source: url)
        case .enrollVoices(let id):
            if let note = app.meeting(id) { VoiceEnrollmentSheet(app: app, note: note) } else { missing }
        case .mergeSpeakers(let id):
            if let note = app.meeting(id) { SpeakerMergeSheet(app: app, note: note) } else { missing }
        case .regroupVoices(let id):
            if let note = app.meeting(id) { VoiceRegroupSheet(app: app, note: note) } else { missing }
        case .settings(let page): SettingsPanel(app: app, page: page)
        case .importTranscript: TranscriptImportSheet(app: app)
        case .capture: CaptureSheet(app: app)
        case .resume(let id):
            if let note = app.meeting(id) { CaptureSheet(app: app, continuing: note) } else { missing }
        case .joinRecordings(let ids): JoinSheet(app: app, ids: ids)
        case .splitRecording(let id, let time):
            if let note = app.meeting(id) { SplitSheet(app: app, note: note, time: time) } else { missing }
        case .speaker(let id, let who, let line):
            if let note = app.meeting(id), let speaker = note.speaker(who) {
                SpeakerSheet(app: app, note: note, speaker: speaker, line: line)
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

// A toggle must read the live set even after the row has been reordered or reused.
extension Set {
    subscript(includes element: Element) -> Bool {
        get { contains(element) }
        set {
            guard newValue != contains(element) else { return }
            if newValue { insert(element) } else { remove(element) }
        }
    }
}

// Reuse native rows for long pickers. Mixing dividers, changing row heights and
// toggles in a lazy stack can keep macOS re-estimating its scroll position.
// Key filtered lists by their query so AppKit doesn't update a scrolling table
// reentrantly when replacing its contents. Keep selections outside that identity.
struct SheetList<Content: View>: View {
    var horizontal: CGFloat = 0
    var vertical: CGFloat = 0
    @ViewBuilder let content: Content

    var body: some View {
        List {
            content
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: vertical, leading: horizontal, bottom: vertical, trailing: horizontal))
                .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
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

private struct CaptureSheet: View {
    let app: Workspace
    @State private var source: String
    @State private var mic = true
    @State private var title: String
    @State private var event: CalendarMeeting?
    @State private var consent = false
    @State private var local = false
    @State private var choice: CaptureChoice
    @State private var windows: [AudioSource: Double] = [:]
    private struct WindowPreview: Equatable {
        let options: Preferences
        let references: Set<UUID>
        let room: Bool
        let microphone: Bool
    }
    private var windowPreview: WindowPreview? {
        guard choice.mode == .live else { return nil }
        var options = app.preferences.forWorkflow(workflow.after)
        options.writer = choice.writer
        return WindowPreview(options: options, references: choice.referenceIDs, room: source == Self.room,
                             microphone: source == Self.room || mic)
    }
    private static let room = "#room"
    private static let system = "#mac"

    let previous: Meeting?

    init(app: Workspace, continuing previous: Meeting? = nil) {
        self.app = app
        self.previous = previous
        let fallback = previous?.origin == .call ? (previous?.captureAppID ?? Self.system) : Self.room
        _source = State(initialValue: previous?.origin == .room ? Self.room : app.pendingApp?.id ?? fallback)
        _mic = State(initialValue: previous?.tracks.contains(.microphone) ?? true)
        _local = State(initialValue: previous?.localOnly == true)
        _event = State(initialValue: app.pendingCalendar)
        _title = State(initialValue: previous?.title ?? app.pendingCalendar?.title ?? "")
        let prefs = app.preferences
        let flow = prefs.workflow
        var initial = CaptureChoice(writer: prefs.writer.supportsAudio ? prefs.writer : .codex)
        if prefs.liveCaptions, let provider = flow.liveEngine.writer {
            initial.mode = .live
            initial.writer = provider
            initial.refine = flow.after.transcribe == .always
        } else if flow.after.transcribe != .off, let provider = flow.after.engine.writer {
            initial.mode = .after
            initial.writer = provider
        }
        _choice = State(initialValue: previous?.localOnly == true ? CaptureChoice() : initial)
    }

    private var workflow: ProcessingWorkflow { app.preferences.workflow }
    private var compareWithModel: Bool {
        workflow.after.canMerge && workflow.after.merge == .astra && endpoint.acceptsAudio &&
        (choice.writer == .codex || choice.writer == .openAI) && choice.hasModelLabels(in: workflow)
    }
    private func modeTitle(_ mode: CaptureMode) -> String {
        if !workflow.after.summarize {
            if mode == .live { return String(localized: "Transcribe in batches while recording") }
            if mode == .after { return String(localized: "Transcribe after recording") }
        }
        return NSLocalizedString(mode.rawValue, comment: "")
    }
    private var chosen: AudioApplication? { app.applications.first { $0.id == source } }
    private var endpoint: Endpoint { app.preferences.endpoints[choice.writer.rawValue] ?? choice.writer.defaultSettings }
    private var speechReady: Bool { app.preferences.parakeet ? app.installed.contains(.parakeet) : app.speechStatus == .installed }
    private var canStart: Bool {
        guard consent, (source == Self.room || source == Self.system || chosen != nil), app.session == nil else { return false }
        if choice.mode == .device { return true }
        if choice.mode != .recap && !endpoint.canTranscribe { return false }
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
        EditorSheet(title: previous == nil ? String(localized: "New recording") : String(localized: "Continue this meeting"), icon: "record.circle", action: String(localized: "Start recording"),
                    enabled: canStart, width: 534, commit: start) {
            if previous != nil {
                Hint(String(localized: "Your new recording will be joined to the previous one. Processing applies to both parts."))
            }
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
                        ForEach(CaptureMode.allCases, id: \.self) { mode in
                            if mode == .device || (mode == .live && app.preferences.liveCaptions)
                                || (mode == .after && workflow.after.transcribe != .off)
                                || (mode == .recap && workflow.after.summarize && workflow.after.transcribe != .off) {
                                Text(modeTitle(mode)).tag(mode)
                            }
                        }
                    }
                    Toggle(String(localized: "Private"), isOn: $local).toggleStyle(.checkbox).disabled(previous?.localOnly == true)
                        .help(String(localized: "Block cloud requests and agent access for this meeting."))
                }
                if choice.mode == .device {
                    let live = app.preferences.liveCaptions && workflow.liveEngine == .device && app.speechStatus == .installed
                    Label(live ? String(format: String(localized: "Live captions · %@"), "\(app.preferences.locale)")
                          : speechReady && workflow.after.transcribe != .off ? String(localized: "Transcribe locally after recording") : String(localized: "Save audio and choose an engine later"),
                          systemImage: live ? "waveform" : "lock.shield")
                    Text(String(localized: "No cloud requests. Private meetings also block later cloud processing and agent access."))
                        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else {
                    processing
                }
            }
            Toggle(String(localized: "Everyone has agreed to be recorded."), isOn: $consent).toggleStyle(.checkbox).fontWeight(.medium)
        }
        .task(id: windowPreview) {
            windows = [:]
            guard let job = windowPreview, let config = job.options.configuration(key: "") else { return }
            let engine = NotebookIntelligence(config: config, uploadKbps: job.options.uploadKbps,
                                              references: app.knownVoices.filter { job.references.contains($0.id) })
            let plan = CapturePlan(mode: .live, options: job.options, engine: engine, fullPass: false)
            let limits = await plan.liveWindows(room: job.room, microphone: job.microphone)
            if !Task.isCancelled { windows = limits }
        }
        .onChange(of: local) { _, flag in
            if flag && !choice.writer.isLocal { choice.writer = .localCompatible; choice.mode = .device }
            choice.confirmed = false
        }
        .onChange(of: choice.mode) { _, mode in
            choice.confirmed = false
            choice.refine = mode == .live && workflow.after.transcribe == .always
            choice.referenceIDs = []
        }
        .onChange(of: endpoint) { _, _ in choice.confirmed = false; choice.referenceIDs = [] }
        .onChange(of: workflow) { _, _ in
            choice.confirmed = false
            choice.referenceIDs = []
            choice.refine = choice.mode == .live && workflow.after.transcribe == .always
        }
        .onChange(of: app.preferences.matchVoices) { _, _ in choice.confirmed = false; choice.referenceIDs = [] }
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
        if choice.mode != .recap && !endpoint.canTranscribe {
            Hint(String(localized: "Choose a model with audio input in Intelligence."))
        }
        if (choice.writer == .codex || choice.writer == .openAI) && endpoint.acceptsAudio && endpoint.speech == nil && choice.mode != .recap {
            if app.preferences.matchVoices && (choice.mode == .live
                ? workflow.liveReferences && workflow.liveLabels : workflow.after.canMatch) {
                ReferencePicker(contacts: app.knownVoices, selection: $choice.referenceIDs, provider: choice.writer.title)
            }
        }
        if choice.mode == .live && workflow.after.transcribe != .off {
            Toggle(String(localized: "Send the tracks again after recording to refine speech and speakers"), isOn: $choice.refine)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
        if choice.mode == .live && workflow.after.canMerge && workflow.after.merge == .astra && !choice.hasModelLabels(in: workflow) {
            Hint(String(localized: "Model merging is skipped without live speaker labels or a full transcription."))
        }
        if choice.mode == .recap && !speechReady {
            Text(String(localized: "No local speech engine is ready. Choose audio processing or enable speech in Settings."))
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        let payload = deliveryDescription
        let terms = choice.writer.isLocal ? String(localized: "Use a trusted local server.") : String(localized: "Usage limits, retention and charges may apply.")
        Text(payload + " " + terms).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !choice.writer.isLocal {
            Toggle(String(format: String(localized: "Allow these requests to %@ for this recording."), "\(choice.writer.title)"), isOn: $choice.confirmed)
                .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var deliveryDescription: String {
        if choice.mode == .recap { return String(localized: "Only the transcript after you stop. Audio stays here.") }
        var parts: [String] = []
        if choice.mode == .live {
            if !windows.isEmpty {
                parts.append(String(format: String(localized: "Send up to %@ per clip and finish the last clip when you stop."),
                                    CapturePlan.intervalLabel(windows)))
            } else {
                parts.append(String(localized: "Send audio in batches while recording."))
            }
        }
        if choice.mode == .after || (choice.refine && workflow.after.transcribe != .off) {
            parts.append(String(localized: "Full tracks are sent after recording for transcription."))
        }
        if compareWithModel {
            parts.append(String(localized: "The selected model will also receive short anonymous voice samples to merge speakers."))
        }
        if workflow.after.summarize { parts.append(String(localized: "The transcript is sent for a recap.")) }
        return parts.joined(separator: " ")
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
        var request = choice
        request.compareAstra = compareWithModel
        app.startRecording(target: target, microphone: source == Self.room || mic, title: title, event: event,
                           localOnly: local || previous?.localOnly == true, followCall: app.preferences.detectMeetings && app.preferences.finishedSetup
                           && chosen?.hasInput == true && chosen?.hasOutput == true, choice: request, continuing: previous?.id)
    }
}

struct OrganizeSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var participants: MeetingParticipants
    @State private var title: String
    @State private var tags: String
    @State private var local: Bool
    @State private var share: Bool

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        _title = State(initialValue: note.title)
        _tags = State(initialValue: note.tags.joined(separator: ", "))
        _participants = State(initialValue: .from(note, contacts: app.knownVoices))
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
            if !note.tracks.isEmpty {
                ParticipantPicker(contacts: app.knownVoices, participants: $participants)
                    .disabled(app.busy[note.id] != nil || note.state == .recording)
            }
            Toggle(String(localized: "Private meeting"), isOn: $local).toggleStyle(.switch).onChange(of: local) { _, flag in if flag { share = false } }
            Text(String(localized: "Block cloud requests and agent access for this meeting. Changing this can stop pending work. It can’t recall data already sent."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let all = app.shareAllMeetings && !local && note.state == .ready
            Toggle(String(localized: "Allow local agents to read this meeting"), isOn: all ? .constant(true) : $share)
                .toggleStyle(.switch).disabled(all || local || !app.preferences.agentAccess && !share)
            if all { Text(String(localized: "Shared through Allow access to all meetings.")).font(.callout) }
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
            let newTitle = String(title.trimmed.prefix(320))
            if newTitle != $0.title {
                $0.title = newTitle
                $0.defaultTitle = false
            }
            $0.tags = Array(Set(labels)).sorted()
            if app.busy[note.id] == nil, participants != .from(note, contacts: app.knownVoices) {
                participants.apply(to: &$0, contacts: app.knownVoices)
            }
        }
        app.sheet = nil
    }
}
