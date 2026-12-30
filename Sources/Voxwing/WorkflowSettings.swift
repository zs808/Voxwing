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

/// One editor, three triggers. Only closed files enter the expensive audio pipeline.
struct WorkflowSettings: View {
    @Bindable var app: Workspace
    @Binding var stage: WorkflowStage
    @Binding var page: SettingsPage

    private var file: Binding<FileWorkflow> {
        stage == .imported ? $app.preferences.workflow.imported : $app.preferences.workflow.after
    }

    var body: some View {
        if stage == .live {
            liveSettings
        } else {
            if stage == .after { automaticCalls }
            processing
            audioSettings
            recordingEdits
            sharedOptions
        }
    }

    var recordingEdits: some View {
        Section {
            if stage == .after {
                toggle("arrow.uturn.forward.circle", String(localized: "Offer to resume interrupted recordings"),
                       $app.preferences.workflow.promptToResume)
            }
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
                Hint(String(localized: "Shared by recording and import. Uses the workflow model and transcript only. Unclear endings are always suggestions."))
            }
        } header: { Text(String(localized: "Recording edits")) }
    }

    private var liveSettings: some View {
        let enabled = app.preferences.liveCaptions
        let device = app.preferences.workflow.liveEngine == .device
        let references = !device && app.preferences.workflow.liveLabels
        return Group {
            Section {
                toggle("captions.bubble", String(localized: "Live transcription"), $app.preferences.liveCaptions)
                if enabled {
                    enginePicker($app.preferences.workflow.liveEngine)
                    toggle("person.2", String(localized: "Speaker separation"), device ? .constant(false) : $app.preferences.workflow.liveLabels)
                        .disabled(device)
                    toggle("person.crop.circle.badge.checkmark", String(localized: "Use voice references"),
                           references && app.preferences.matchVoices ? $app.preferences.workflow.liveReferences : .constant(false))
                        .disabled(!references || !app.preferences.matchVoices)
                }
            } header: {
                Text(String(localized: "Live captions"))
            } footer: {
                Hint(enabled ? (device
                    ? String(localized: "Apple Speech shows live text. Separate voices after recording.")
                    : String(localized: "Confirm cloud captions and select any reference voices when starting a recording."))
                    : String(localized: "Only audio is captured. Choose what happens next in After recording."))
            }
            Section {
                Label(String(localized: "Save power while recording"), systemImage: "leaf")
                Hint(String(localized: "Model transcription uses Audio per request while recording. Summaries wait until you stop. Automatic calls never stream to a provider."))
            }
        }
    }

    private var automaticCalls: some View {
        let provider = app.preferences.automaticEngine
        let ready = !app.preferences.eligibleAutomaticApps.isEmpty
        return Section {
            if provider == .device {
                LabeledContent(String(localized: "Automatic calls"), value: provider.title)
            } else {
                toggle("phone.badge.checkmark", String(format: String(localized: "Process automatic calls with %@"), provider.title),
                       $app.preferences.automaticCloudEnabled)
                    .disabled(!ready)
            }
        } footer: {
            if !ready {
                link(String(localized: "Set up automatic recording and the allowlist"), .recording)
            } else if provider != .device {
                Hint(String(localized: "When an allowed call ends, send audio, speaker clips and transcript as configured. Charges may apply. Private meetings, voice contacts and notes stay local. Changing providers or the allowlist turns this off."))
            } else if file.wrappedValue.transcribe == .off {
                Hint(String(localized: "Transcription is off. Automatic calls need local captions or transcription for a summary."))
            } else {
                Hint(String(localized: "Allowed calls use the steps below on this Mac when recording ends."))
            }
        }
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

    private var processing: some View {
        let value = file.wrappedValue
        let enabled = value.transcribe != .off
        let liveText = stage == .after && app.preferences.liveCaptions
        let canProcessText = enabled || liveText
        let usesLiveProvider = liveText && app.preferences.workflow.liveEngine != .device
        let engine = usesLiveProvider ? app.preferences.workflow.liveEngine : value.engine
        let local = engine == .device || !enabled && !usesLiveProvider
        let localClustering = value.merge == .automatic || value.merge == .local
        return Section {
            if stage == .after {
                HStack {
                    row("text.bubble", String(localized: "Transcription"))
                    Spacer()
                    Picker(String(localized: "Transcription"), selection: file.transcribe) {
                        Text(String(localized: "Off")).tag(FileWorkflow.Mode.off)
                        Text(String(localized: "Reuse live text")).tag(FileWorkflow.Mode.automatic)
                        Text(String(localized: "Full transcription")).tag(FileWorkflow.Mode.always)
                    }.labelsHidden().fixedSize()
                }
            } else {
                toggle("text.bubble", String(localized: "Transcription"), Binding(
                    get: { file.wrappedValue.transcribe != .off },
                    set: { file.wrappedValue.transcribe = $0 ? .automatic : .off }))
            }
            if usesLiveProvider {
                LabeledContent {
                    Text(engine.title)
                } label: { row("cpu", String(localized: "Use live provider")) }
            } else if enabled {
                enginePicker(file.engine)
            }
            if canProcessText {
                toggle("person.2", String(localized: "Speaker separation"), file.separate)
                let available = value.separate && app.preferences.matchVoices
                toggle("person.crop.circle.badge.checkmark", String(localized: "Automatically match voices"),
                       available ? file.match : .constant(false)).disabled(!available)
                DisclosureGroup {
                    toggle("speaker.slash", String(localized: "Mark quiet background noise"), file.detectNoise)
                        .help(String(localized: "Check short, unnamed speakers against the original audio. Restore from Noise."))
                    if !local {
                        HStack {
                            row("arrow.triangle.merge", String(localized: "Merge across clips"))
                            Spacer()
                            Picker(String(localized: "Merge across clips"), selection: file.merge) {
                                Text(String(localized: "Off")).tag(WorkflowMerge.off)
                                Text(String(localized: "Auto")).tag(WorkflowMerge.automatic)
                                Text(String(localized: "Local voice clustering")).tag(WorkflowMerge.local)
                                Text(String(localized: "Audio model")).tag(WorkflowMerge.astra)
                            }.labelsHidden().fixedSize()
                        }.disabled(!value.separate)
                    }
                } label: {
                    row("slider.horizontal.3", String(localized: "Noise and speaker grouping"))
                }
            }
            if stage == .imported && !enabled {
                toggle("sparkles", String(localized: "Summarize imported text"), file.summarize)
            } else if canProcessText {
                toggle("sparkles", String(localized: "Automatically generate recap"), file.summarize)
            }
            if value.summarize && (canProcessText || stage == .imported) {
                TitlePolicyPicker(policy: $app.preferences.titlePolicy, showIcon: true)
            }
        } header: {
            Text(String(localized: "Transcript and summary"))
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                if !value.summarize && (canProcessText || stage == .imported) {
                    Hint(String(localized: "Review speakers in the transcript, then choose Summarize in the Summary tab."))
                }
                if liveText && !usesLiveProvider && !local && value.transcribe == .automatic {
                    Hint(String(localized: "Automatic calls reuse local captions when available. Starting a recording with cloud transcription sends the full recording afterward."))
                } else if liveText && !usesLiveProvider && !local {
                    Hint(String(localized: "Choosing a cloud provider after local captions sends the recording for full transcription once confirmed."))
                } else if stage == .after && value.transcribe == .automatic {
                    Hint(String(localized: "Reuse live text when available. Otherwise transcribe the recording once."))
                }
                if canProcessText && value.separate {
                    if !app.preferences.matchVoices {
                        Button(String(localized: "Enable matching in Voice library")) { stage = .library }.buttonStyle(.link)
                    }
                    if local && !app.preferences.speakerSeparation || (local || localClustering) && !app.installed.contains(.speakers) {
                        link(String(localized: "Set up local separation in Speech"), .models)
                    }
                    if local {
                        Hint(String(localized: "Local speaker separation analyzes the full track. No cross-clip merge is needed."))
                    } else if value.merge == .astra && usesLiveProvider && !app.preferences.workflow.liveLabels && value.transcribe != .always {
                        Hint(String(localized: "Model merging is skipped without live speaker labels or a full transcription."))
                    } else if value.merge == .astra {
                        Hint(String(localized: "Model comparison sends short speaker clips to the audio provider."))
                    } else if value.merge == .automatic {
                        Hint(String(localized: "Auto uses local clustering for unresolved model labels when available."))
                    }
                }
                if stage == .imported { Hint(String(localized: "Batch imports stay local.")) }
            }
        }
    }

    private var sharedOptions: some View {
        Section {
            DisclosureGroup {
                source(String(localized: "Playback source"), $app.preferences.workflow.playbackEnhanced)
                source(String(localized: "Transcription source"), $app.preferences.workflow.transcriptionEnhanced)
                source(String(localized: "Voice comparison source"), $app.preferences.workflow.voicesEnhanced)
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

    private func enginePicker(_ selection: Binding<WorkflowEngine>) -> some View {
        let selected = selection.wrappedValue.writer
        let endpoint = selected.map { app.preferences.endpoints[$0.rawValue] ?? $0.defaultSettings }
        return HStack {
            row("cpu", String(localized: "Transcription engine"))
            Spacer(minLength: 8)
            if let endpoint {
                Button { page = .intelligence } label: {
                    HStack(spacing: 4) {
                        if endpoint.supportsAudio == true || endpoint.speech != nil {
                            Image(systemName: "waveform").help(String(localized: "Audio input"))
                        }
                        Text(endpoint.canTranscribe ? endpoint.transcriptionModel : String(localized: "Audio input required"))
                            .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                }.buttonStyle(.link).help(endpoint.transcriptionModel)
            }
            Picker(String(localized: "Transcription engine"), selection: selection) {
                ForEach(WorkflowEngine.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
        }
    }

    private func source(_ title: String, _ selection: Binding<Bool>) -> some View {
        Picker(title, selection: selection) {
            Text(String(localized: "Original audio")).tag(false)
            Text(String(localized: "Enhanced audio")).tag(true)
        }
    }

    private func link(_ title: String, _ destination: SettingsPage) -> some View {
        Button(title) { page = destination }.buttonStyle(.link)
    }
}
