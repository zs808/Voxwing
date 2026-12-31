import AppKit
import FinchEngine
import ServiceManagement
import SwiftUI

struct SettingsPanel: View {
    @Bindable var app: Workspace
    @State private var page: SettingsPage
    @State private var stage: RecognitionTab
    @Environment(\.dismiss) private var dismiss

    init(app: Workspace, page: SettingsPage, stage: RecognitionTab = .settings) {
        self.app = app
        _page = State(initialValue: page)
        _stage = State(initialValue: stage)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    BrandMark(size: 36)
                    Text("Voxwing").font(.title3.bold())
                }.padding(.horizontal, 12).padding(.top, 16)
                List(SettingsPage.allCases, selection: $page) { item in
                    Label(NSLocalizedString(item.rawValue, comment: ""), systemImage: item.symbol)
                        .foregroundStyle(.primary).tag(item)
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
            }.frame(width: 188)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(NSLocalizedString(page.rawValue, comment: "")).font(.title2.bold())
                    Spacer()
                    if let message = app.banner { Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                    Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
                        .buttonStyle(.bordered).foregroundStyle(.primary)
                }.padding(.horizontal, 22).padding(.top, 18)
                if page == .workflow {
                    Picker(String(localized: "Voice recognition"), selection: $stage) {
                        ForEach(RecognitionTab.allCases) { item in
                            Text(NSLocalizedString(item.rawValue, comment: "")).tag(item)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.large)
                    .padding(.horizontal, 22).padding(.top, 14)
                }
                Form {
                    switch page {
                    case .general: GeneralSettings(app: app)
                    case .recording:
                        RecordingSettings(app: app) {
                            stage = .settings
                            page = .workflow
                        }
                    case .workflow:
                        if stage == .library { VoiceDirectory(app: app) }
                        else { RecognitionSettings(app: app, page: $page) }
                    case .models: SpeechSettingsPage(app: app)
                    case .intelligence: ProviderSettings(app: app)
                    case .privacy: PrivacySettings(app: app)
                    case .agents: AgentSettings(app: app)
                    case .about: AboutView(app: app)
                    }
                }
                .id(page.rawValue + stage.rawValue)
                .formStyle(.grouped).scrollContentBackground(.hidden)
                .clipped()
                .overlay(alignment: .top) {
                    if page == .recording {
                        LinearGradient(colors: [Color(nsColor: .windowBackgroundColor), .clear],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 10).allowsHitTesting(false)
                    }
                }
            }.background(.background.secondary)
        }
        .frame(width: 808, height: 622)
    }
}

struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralSettings: View {
    @Bindable var app: Workspace
    @State private var launch = SMAppService.mainApp.status == .enabled
    @State private var approval = SMAppService.mainApp.status == .requiresApproval
    var body: some View {
        Section {
            Picker(String(localized: "Appearance"), selection: $app.preferences.theme) {
                ForEach(DisplayTheme.allCases) { Text(NSLocalizedString($0.rawValue, comment: "")).tag($0) }
            }
            // Swift 6.3 crashes generating the isolated setter for a direct method reference.
            Toggle(String(localized: "Open at login"), isOn: Binding(get: { launch }, set: { changeLaunch($0) })).disabled(app.demo)
            if approval {
                Button(String(localized: "Review Login Items…")) { SMAppService.openSystemSettingsLoginItems() }
            }
            Toggle(String(localized: "Floating controls during recording"), isOn: $app.preferences.floatingControls)
        }
        Section(String(localized: "Keyboard")) {
            Toggle(String(localized: "Global shortcuts"), isOn: $app.preferences.shortcuts)
            if let error = app.shortcutStatus { Text(error).foregroundStyle(.orange) }
            ForEach(ShortcutController.keys.indices, id: \.self) { i in
                let shortcut = ShortcutController.keys[i]
                LabeledContent(shortcut.2) {
                    Text("⌃⌥" + shortcut.1).font(.system(.body, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 3).background(.quaternary, in: .rect(cornerRadius: 6))
                }
            }
        }
        Section {
            Button(String(localized: "Explore an example meeting")) {
                app.sheet = nil
                app.addExample()
            }
        }
    }

    private func changeLaunch(_ value: Bool) {
        guard !app.demo else { return }
        Task {
            do {
                if value { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch { app.report(error) }
            launch = SMAppService.mainApp.status == .enabled
            approval = SMAppService.mainApp.status == .requiresApproval
        }
    }
}

private struct RecordingSettings: View {
    @Bindable var app: Workspace
    let editWorkflow: () -> Void
    @State private var confirmAuto = false
    @State private var showAllowlist = false
    @State private var trusted = ParticipantHints.authorized

    var body: some View {
        Section(String(localized: "Call detection")) {
            Toggle(String(localized: "Detect when a call starts"), isOn: $app.preferences.detectMeetings)
            Hint(String(localized: "Voxwing looks for an app using input and output together for three seconds. Music playback alone won’t trigger a prompt."))
            if !app.preferences.finishedSetup {
                Button(String(localized: "Finish setup and apply detection settings")) { app.preferences.finishedSetup = true }
            }
            if app.preferences.detectMeetings {
                Toggle(String(localized: "Include unfamiliar apps"), isOn: $app.preferences.includeUnknown)
                Toggle(String(localized: "Stop 15 seconds after the call ends"), isOn: $app.preferences.stopAfterCall)
                Toggle(String(localized: "Record recognized calls after a countdown"), isOn: Binding(get: { app.preferences.autoStart }, set: {
                    if $0 { confirmAuto = true } else { app.preferences.autoStart = false }
                }))
                Button(String(localized: "Automatic recording allowlist")) { showAllowlist = true }
                    .sheet(isPresented: $showAllowlist) { RecordingAllowlist(app: app) }
                if app.preferences.automaticApps.isEmpty {
                    Hint(String(localized: "The allowlist is empty. Calls will only trigger a prompt."))
                }
                if app.preferences.autoStart {
                    Stepper(String(format: String(localized: "Countdown · %@ seconds"), "\(app.preferences.autoDelay)"), value: $app.preferences.autoDelay, in: 5...60, step: 5)
                    LabeledContent(String(localized: "After recording")) {
                        Button(action: editWorkflow) {
                            HStack(spacing: 5) {
                                Text(app.preferences.automaticCloudEnabled ? app.preferences.automaticEngine.title : WorkflowEngine.device.title)
                                Image(systemName: "chevron.right").font(.caption)
                            }
                        }.buttonStyle(.link).help(String(localized: "Voice recognition"))
                    }
                    Hint(String(localized: "Requires an authorized microphone and captures the app’s entire audio output, including other browser tabs."))
                }
                TextField(String(localized: "Ignored bundle IDs"), text: $app.preferences.ignoreApps, prompt: Text("com.example.app, …"))
                if !app.applications.isEmpty {
                    Menu(String(localized: "Ignore an active app")) {
                        ForEach(app.applications) { audio in
                            Button(audio.name) {
                                app.preferences.ignoreApps = app.preferences.exclusions.union([audio.bundleID]).sorted().joined(separator: ", ")
                            }
                        }
                    }
                }
            }
            if let warning = app.detectionIssue { Hint(warning) }
        }
        .confirmationDialog(String(localized: "Automatically record detected calls?"), isPresented: $confirmAuto, titleVisibility: .visible) {
            Button(String(localized: "Enable automatic recording")) { app.preferences.autoStart = true }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Use only with permission from everyone involved. The countdown gives you time to cancel. A browser or call app can be detected even when no meeting is in progress."))
        }
        AudioProcessingSettings(app: app)
        Section(String(localized: "Meeting context")) {
            Toggle(String(localized: "Show upcoming calendar events"), isOn: Binding(get: { app.preferences.calendar }, set: { enabled in
                if enabled { app.enableCalendar() } else { app.preferences.calendar = false; app.preferences.calendarReminder = false }
            })).disabled(app.demo)
            if app.preferences.calendar {
                Toggle(String(localized: "Remind me a minute before meetings"), isOn: $app.preferences.calendarReminder)
            }
            Toggle(String(localized: "Suggest the active speaker’s name"), isOn: $app.preferences.participantHints).disabled(app.demo)
            if app.preferences.participantHints {
                Hint(String(localized: "Voxwing looks for speaker labels in the foreground call window of Zoom, Teams, FaceTime or Webex. It needs Accessibility access. Browser content is excluded."))
                if !trusted {
                    Button(String(localized: "Allow Accessibility…")) { trusted = ParticipantHints.request() }
                }
            }
        }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            trusted = ParticipantHints.authorized
        }
    }
}

private struct PrivacySettings: View {
    @Bindable var app: Workspace

    var body: some View {
        Section(String(localized: "Library")) {
            Label(String(localized: "Encrypted notes and voice profiles"), systemImage: "lock.shield")
            Hint(String(localized: "Voxwing uses AES-GCM and a key in your login keychain. Audio files are separate, restricted to your Mac account and unencrypted by Voxwing. Use FileVault to protect your disk."))
            Picker(String(localized: "Delete audio"), selection: Binding(get: { app.preferences.lifetime }, set: { policy in
                if policy == .keep { app.preferences.lifetime = policy }
                else if app.preferences.lifetime != policy { app.confirmation = .retention(policy) }
            })) {
                ForEach(AudioLifetime.allCases) { Text(NSLocalizedString($0.rawValue, comment: "")).tag($0) }
            }
            Hint(String(localized: "Retention also applies to saved recordings. Originals used by edited copies or pending split suggestions are kept."))
            if let vault = app.vault {
                Button(String(localized: "Show local files in Finder")) { NSWorkspace.shared.open(vault.root) }
            }
        }
        Section(String(localized: "Data sharing")) {
            Hint(String(localized: "Remote processing requires a confirmation. Private meetings exclude cloud requests and local agents. Your local model server can still handle content, so only configure servers you trust."))
            Hint(String(localized: "The search index lives in memory. Calendar access and speaker suggestions are optional. Locking this Mac keeps recording and pauses playback. Sleep stops recording."))
            Button(String(localized: "Open Privacy & Security…")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
}

struct VoiceBackendPicker: View {
    @Binding var backend: TurnBackend

    var body: some View {
        Picker(String(localized: "Voice matching processor"), selection: $backend) {
            Text(String(localized: "Neural Engine (ANE)")).tag(TurnBackend.neuralEngine)
            Text("Core ML · GPU").tag(TurnBackend.gpu)
            Text("Core ML · CPU").tag(TurnBackend.cpu)
            Text(String(localized: "Original CPU (sherpa-onnx)")).tag(TurnBackend.sherpa)
        }
        Hint(String(localized: "Used for regrouping and turn review. Core ML can use the CPU for some operations. The original CPU engine takes over if acceleration is unavailable."))
    }
}

struct RecognitionModels: View {
    @Bindable var app: Workspace
    @State private var accelerationReady = false
    var body: some View {
        let ready = app.installed.contains(.turnReview) && app.installed.contains(.speakers)
        Section {
            Label(ready ? String(localized: "Local recognition ready") : String(localized: "Install local recognition models"),
                  systemImage: ready ? "checkmark.circle.fill" : "arrow.down.circle")
                .foregroundStyle(ready ? Color.secondary : Color.accentColor)
            if !ready {
                if app.installing != nil {
                    ProgressView(value: app.installProgress)
                } else if !app.installed.contains(.speakers) {
                    Button(String(localized: "Install speaker recognition")) { app.install(.speakers) }
                        .disabled(app.demo)
                } else {
                    Button(String(localized: "Download CAM++ and ERes2NetV2 (100 MB)")) { app.install(.turnReview) }
                        .disabled(app.demo)
                }
            }
            DisclosureGroup {
                Toggle(String(localized: "Learn from confirmed speakers on this Mac"), isOn: $app.preferences.learnVoices)
                    .disabled(!app.preferences.matchVoices)
                Hint(String(localized: "Choose to learn the preview when confirming a name. Up to six learned voiceprints per contact stay on this Mac."))
                if app.installed.contains(.turnReview) {
                    if accelerationReady {
                        VoiceBackendPicker(backend: $app.preferences.voiceBackend)
                    } else {
                        Hint(String(localized: "Using the original CPU engine. The optional Core ML models are not installed."))
                    }
                }
            } label: {
                Label(String(localized: "Learning and acceleration"), systemImage: "slider.horizontal.3")
            }.task(id: ready) { accelerationReady = TurnBackend.accelerationInstalled }
        }
    }
}

private struct AgentSettings: View {
    @Bindable var app: Workspace
    private var helper: String { Bundle.main.bundleURL.appending(path: "Contents/MacOS/voxwing-mcp").path }
    var body: some View {
        Section {
            Toggle(String(localized: "Allow read-only local agent access"), isOn: $app.preferences.agentAccess).disabled(app.demo)
            Toggle(String(localized: "Allow access to all meetings"), isOn: $app.shareAllMeetings)
                .disabled(!app.preferences.agentAccess || app.demo)
            Hint(String(localized: "Includes current and future completed meetings, even archived ones. Private meetings stay hidden. Turn off to restore individual selections."))
            Hint(String(localized: "For this launch, any process running as your Mac user can read selected meetings’ titles, dates, speakers, summaries, notes and transcripts. Agents may send text to a cloud model. Audio and voice profiles are excluded."))
            if app.preferences.agentAccess {
                Label(app.agentStatus ? String(localized: "Listening on a local socket") : String(localized: "Server stopped"),
                      systemImage: app.agentStatus ? "checkmark.circle" : "exclamationmark.triangle")
            }
        }
        Section(String(localized: "MCP server")) {
            Text(helper).font(.system(.caption, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Button(String(localized: "Copy executable path")) { app.copy(helper) }
            Hint(String(localized: "Register as a stdio server with no arguments. Voxwing must be running. Nothing is registered automatically."))
        }
        Section(String(localized: "Shared meetings")) {
            let available = app.meetings.filter { !$0.localOnly && $0.state == .ready }
            if available.isEmpty { Hint(String(localized: "No eligible meetings.")) }
            if app.shareAllMeetings {
                ForEach(available) { note in
                    Label(note.title, systemImage: "checkmark.circle.fill").lineLimit(1)
                }
            } else {
                ForEach(available) { note in
                    Toggle(note.title, isOn: Binding(get: { note.shareWithAgents }, set: { value in
                        app.setPrivacy(note.id, local: false, share: value)
                    })).disabled(!app.preferences.agentAccess && !note.shareWithAgents)
                }
            }
        }
    }
}

private struct AboutView: View {
    let app: Workspace
    var body: some View {
        Section {
            VStack(spacing: 7) {
                BrandMark(size: 104)
                Text("Voxwing").font(.title.bold())
                Text(String(localized: "Version ") + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? String(localized: "Development")))
                    .foregroundStyle(.secondary)
                Text(String(localized: "Meeting notes for Apple silicon")).font(.body)
                if app.demo { Text(String(localized: "Example library")).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity).padding(.vertical, 10)
        }
        Section {
            Link(String(localized: "GitHub repository"), destination: Product.repository)
            Link(String(localized: "Report an issue"), destination: Product.repository.appending(path: "issues"))
            if let path = Bundle.main.resourceURL?.appending(path: String(localized: "Licenses")) {
                Button(String(localized: "Licenses and acknowledgments")) { NSWorkspace.shared.open(path) }
            }
            Hint(String(localized: "© 2026 Robin Vivant. Released under the MIT License. Optional speech models have separate licenses."))
        }
    }
}
