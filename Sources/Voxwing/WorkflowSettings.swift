import FinchEngine
import SwiftUI

struct TitlePolicyPicker: View {
    @Binding var policy: MeetingTitlePolicy
    var showIcon = false
    var body: some View {
        Picker(selection: $policy) {
            Text(String(localized: "Keep current title")).tag(MeetingTitlePolicy.keep)
            Text(String(localized: "Replace default titles only")).tag(MeetingTitlePolicy.defaults)
            Text(String(localized: "Retitle with each summary")).tag(MeetingTitlePolicy.always)
        } label: {
            HStack(spacing: 9) {
                if showIcon {
                    Image(systemName: "textformat").foregroundStyle(.tint).frame(width: 20).accessibilityHidden(true)
                }
                Text(String(localized: "Meeting title"))
            }
        }
        .help(String(localized: "Applies to all model summaries. Retitling also replaces custom titles."))
    }
}

/// Recording and import share recognition policy, with independent triggers.
struct RecognitionSettings: View {
    @Bindable var app: Workspace
    @Binding var page: SettingsPage

    var body: some View {
        Section {
            Toggle(String(localized: "Automatically identify speakers"), isOn: $app.preferences.matchVoices)
            if app.preferences.matchVoices {
                Toggle(String(localized: "Identify after recording"), isOn: $app.preferences.workflow.recognizeAfter)
                Toggle(String(localized: "Identify on import"), isOn: $app.preferences.workflow.recognizeImports)
            }
        } footer: {
            Hint(String(localized: "Compare each turn with contacts and meeting samples on this Mac. Grouping, noise filtering and verification run automatically."))
        }.toggleStyle(.switch)

        Section {
            Toggle(String(localized: "Transcribe in batches while recording"), isOn: $app.preferences.liveCaptions)
            LabeledContent(String(localized: "Transcription engine")) {
                Button(app.preferences.workflow.shared.engine.title) { page = .intelligence }.buttonStyle(.link)
            }
            Toggle(String(localized: "Automatically generate recap"), isOn: $app.preferences.workflow.shared.summarize)
            if app.preferences.workflow.shared.summarize {
                TitlePolicyPicker(policy: $app.preferences.titlePolicy, showIcon: true)
            }
        } footer: {
            Hint(app.preferences.workflow.shared.summarize
                 ? String(localized: "Applies to recordings and imports. Manual identification never generates a recap.")
                 : String(localized: "Review speakers in the transcript, then choose Summarize in the Summary tab."))
        }.toggleStyle(.switch)
        RecognitionModels(app: app)
        if app.preferences.autoStart || app.preferences.automaticCloudEnabled { automaticCalls }
    }

    private var automaticCalls: some View {
        let provider = app.preferences.automaticEngine
        let ready = !app.preferences.eligibleAutomaticApps.isEmpty
        return Section {
            if provider == .device {
                LabeledContent(String(localized: "Automatic calls"), value: provider.title)
            } else {
                Toggle(String(format: String(localized: "Process automatic calls with %@"), provider.title),
                       isOn: $app.preferences.automaticCloudEnabled).toggleStyle(.switch)
                    .disabled(!ready)
            }
        } footer: {
            if !ready {
                Button(String(localized: "Set up automatic recording and the allowlist")) { page = .recording }.buttonStyle(.link)
            } else if provider != .device {
                Hint(String(localized: "After an allowed call, send audio if transcription is needed and text for enabled meeting splits or recaps. Charges may apply. Private meetings, voice contacts and notes stay local. Changing providers or the allowlist turns this off."))
            } else if app.preferences.workflow.shared.transcribe == .off {
                Hint(String(localized: "Transcription is off. Automatic calls need local captions or transcription for a summary."))
            } else {
                Hint(String(localized: "Allowed calls are processed on this Mac after recording."))
            }
        }
    }

}

struct AudioProcessingSettings: View {
    @Bindable var app: Workspace
    private var file: Binding<FileWorkflow> { $app.preferences.workflow.shared }

    var body: some View {
        audioSettings
        sharedOptions
        recordingEdits
    }

    var recordingEdits: some View {
        Section {
            toggle("arrow.uturn.forward.circle", String(localized: "Offer to resume interrupted recordings"),
                       $app.preferences.workflow.promptToResume)
            Picker(selection: $app.preferences.workflow.splitMode) {
                Text(String(localized: "Off")).tag(SplitMode.off)
                Text(String(localized: "Suggest only")).tag(SplitMode.suggest)
                Text(String(localized: "Split automatically")).tag(SplitMode.automatic)
            } label: { row("scissors", String(localized: "AI meeting split")) }
            if app.preferences.workflow.splitMode != .off {
                if file.wrappedValue.summarize {
                    toggle("text.alignleft", String(localized: "Summarize after-meeting discussions"),
                           $app.preferences.workflow.summarizeDiscussion)
                }
                Hint(String(localized: "Recording and import share these settings. Splitting uses the transcript only."))
            }
        } header: { Text(String(localized: "Recording edits")) }
    }

    private var audioSettings: some View {
        Section {
            toggle("waveform.path.ecg", String(localized: "Check audio quality"), Binding(
                get: { file.wrappedValue.measuresAudio },
                set: { enabled in
                    var value = file.wrappedValue
                    value.inspect = enabled
                    if !enabled { value.enhance = .off }
                    file.wrappedValue = value
                }))
            policy("waveform", String(localized: "Speech enhancement"), Binding(
                get: { file.wrappedValue.enhance },
                set: { mode in
                    var value = file.wrappedValue
                    value.enhance = mode
                    if mode != .off { value.inspect = true }
                    file.wrappedValue = value
                }))
            policy("arrow.down.right.and.arrow.up.left", String(localized: "Audio compression"), file.compress)
        } header: {
            Text(String(localized: "Audio processing"))
        } footer: {
            if file.wrappedValue.enhance == .automatic {
                Hint(String(localized: "Auto balances speech when the range reaches 12 LU and at least 10% of speech is quiet."))
            }
            if file.wrappedValue.compress == .automatic {
                Hint(String(localized: "Auto compresses recordings of 30 seconds or longer."))
            }
        }
    }

    private var sharedOptions: some View {
        Section {
            DisclosureGroup {
                source(String(localized: "Playback source"), $app.preferences.workflow.playbackEnhanced)
                source(String(localized: "Transcription source"), $app.preferences.workflow.transcriptionEnhanced)
                source(String(localized: "Voice comparison source"), $app.preferences.workflow.voicesEnhanced)
                Hint(String(localized: "Identification checks the original against an adaptive copy. Choosing enhanced audio prefers an existing enhanced track for the second check."))
                Hint(String(localized: "Enhanced audio falls back to the original when no enhanced track exists."))
                Picker(String(localized: "Audio quality"), selection: $app.preferences.compressionKbps) {
                    Text(String(localized: "Compact · 24 kbps")).tag(24)
                    Text(String(localized: "Standard · 32 kbps")).tag(32)
                    Text(String(localized: "High · 48 kbps")).tag(48)
                }
                Toggle(String(localized: "Also keep uncompressed tracks"), isOn: $app.preferences.keepOriginal)
                Hint(String(localized: "Audio retention applies to both versions. External files are never modified."))
            } label: {
                row("slider.horizontal.3", String(localized: "Audio sources and storage"))
            }
        } header: { Text(String(localized: "Shared settings")) }
    }

    private func row(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 20).accessibilityHidden(true)
            Text(title)
        }
    }

    private func toggle(_ symbol: String, _ title: String, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) { row(symbol, title) }.toggleStyle(.switch)
    }

    private func policy(_ symbol: String, _ title: String, _ binding: Binding<FileWorkflow.Mode>) -> some View {
        HStack {
            row(symbol, title)
            Spacer()
            Picker(title, selection: binding) {
                Text(String(localized: "Off")).tag(FileWorkflow.Mode.off)
                Text(String(localized: "Auto")).tag(FileWorkflow.Mode.automatic)
                Text(String(localized: "Always")).tag(FileWorkflow.Mode.always)
            }.labelsHidden().fixedSize()
        }
    }

    private func source(_ title: String, _ selection: Binding<Bool>) -> some View {
        Picker(title, selection: selection) {
            Text(String(localized: "Original audio")).tag(false)
            Text(String(localized: "Enhanced audio")).tag(true)
        }
    }

}
