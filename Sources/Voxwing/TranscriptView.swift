import FinchEngine
import SwiftUI

extension Meeting {
    func transcriptLines(matching query: String, speaker: String?) -> [Utterance] {
        transcriptLines(matching: query, speaker: speaker, activity: SpeakerActivity(self))
    }

    func transcriptLines(matching query: String, speaker: String?, activity: SpeakerActivity,
                         group: SpeakerGroup = .voices) -> [Utterance] {
        let term = query.trimmed
        let filterGroup = group != .all && (group != .voices || activity.count(.noise) > 0)
        if term.isEmpty && speaker == nil && !filterGroup { return utterances }
        var matchesName: [String: Bool] = [:]
        return utterances.filter { line in
            if activity.shorts.contains(line.id) {
                return speaker == nil && (group == .voices || group == .all || group == .short)
                    && (term.isEmpty || line.text.localizedStandardContains(term))
            }
            if filterGroup && !activity.includes(line.speaker, in: group) { return false }
            if let speaker, speaker != line.speaker { return false }
            if term.isEmpty { return true }
            if matchesName[line.speaker] == nil {
                matchesName[line.speaker] = label(line.speaker).localizedStandardContains(term)
            }
            return matchesName[line.speaker] == true || line.text.localizedStandardContains(term)
        }
    }
}

struct TranscriptView: View {
    @Bindable var app: Workspace
    let note: Meeting
    let live: LiveSession?
    let activity: SpeakerActivity
    @Binding var group: SpeakerGroup
    @State private var speaker: String?
    @State private var follow = true
    @State private var pointed: UUID?
    @State private var showingChecks = false
    @State private var audit: VoiceAuditSession?
    private enum ReviewFilter { case corrections, uncertain }
    @State private var reviewFilter: ReviewFilter?

    var body: some View {
        // Keep filtering outside the scroll reader and interim caption updates.
        let preview = app.previews[note.id]
        let people = activity.members(group)
        let selection = speaker.flatMap { id in people.contains { $0.id == id } ? id : nil }
        let visible = preview == nil ? note.transcriptLines(matching: app.findText, speaker: selection, activity: activity, group: group) : []
        let lines = reviewedLines(visible)
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TranscriptSearch(app: app)
                if !app.findText.isEmpty {
                    SmallAction(title: String(localized: "Clear search"), symbol: "xmark.circle.fill") { app.findText = "" }
                }
                if preview == nil && (live != nil || app.player.playing) {
                    Toggle(String(localized: "Follow"), isOn: $follow).toggleStyle(.checkbox)
                }
                if preview != nil {
                    Label(String(localized: "Transcript preview"), systemImage: "waveform")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    if live == nil, !app.demo, !note.tracks.isEmpty, !note.utterances.isEmpty {
                        Button {
                            if let ready = app.voiceAudit, ready.source == note {
                                audit = ready
                            } else {
                                app.startVoiceAudit(note)
                            }
                        } label: {
                            Label(String(localized: "Review groups"), systemImage: "headphones")
                        }
                        .disabled(app.busy[note.id] != nil || app.auditing != nil || app.session != nil)
                        .help(String(localized: "Compare clean, single-speaker excerpts locally. No automatic changes."))
                    }
                    if !people.isEmpty {
                        let all = String(format: String(localized: "All labels (%@)"), people.count.formatted())
                        // Measure just the selected label when the page opens.
                        let label = selection.flatMap { note.speaker($0)?.label } ?? all
                        Menu {
                            Picker(String(localized: "Filter speaker"), selection: Binding(get: { selection }, set: { speaker = $0 })) {
                                Text(all).tag(String?.none)
                                ForEach(people) { Text($0.label).tag(Optional($0.id)) }
                            }.pickerStyle(.inline).labelsHidden()
                        } label: {
                            Text(label).lineLimit(1)
                        }.frame(maxWidth: 150)
                            .accessibilityLabel(String(localized: "Filter speaker"))
                            .accessibilityValue(label)
                            .help(String(localized: "Labels keep their original numbers after a merge."))
                    }
                    SmallAction(title: lines.count == note.utterances.count ? String(localized: "Copy transcript")
                                : String(localized: "Copy visible transcript"), symbol: "doc.on.doc") {
                        var copy = note
                        copy.utterances = lines
                        app.copy(copy.export(.text))
                    }.disabled(lines.isEmpty)
                }
            }.padding(.vertical, 11)
            if let preview {
                TranscriptPreviewView(app: app, note: note, preview: preview)
            } else {
                let checks = note.pendingVoiceChecks(excluding: activity.shorts)
                if !checks.isEmpty {
                    HStack {
                        Label(String(format: String(localized: "Check speaker on %@ turns"), "\(checks.count)"),
                              systemImage: "person.wave.2").fontWeight(.medium)
                        Spacer()
                        Button(String(localized: "Review turns…")) { showingChecks = true }
                            .disabled(app.busy[note.id] != nil)
                    }.padding(.bottom, 10)
                }
                if note.canUndoAudit {
                    HStack(spacing: 8) {
                        if let report = note.auditRematch {
                            Text(String(format: String(localized: "Compared %@"), report.checked.formatted()))
                                .foregroundStyle(.secondary)
                            reviewButton(.corrections, String(localized: "Auto-corrected %@"), report.changed.count)
                            reviewButton(.uncertain, String(localized: "Uncertain %@"), report.uncertain.count)
                        } else {
                            Label(String(localized: "Listening review saved"), systemImage: "checkmark.circle")
                        }
                        Spacer()
                        Button(note.auditRematch == nil ? String(localized: "Undo listening review") :
                               String(localized: "Undo review & rematch")) { app.restoreTranscript(note.id) }
                            .disabled(app.busy[note.id] != nil || note.state == .recording)
                            .help(String(localized: "Restore speaker assignments before the review and automatic rematch."))
                    }.font(.callout).padding(.bottom, 9)
                } else if let changes = note.speakerChanges {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(format: String(localized: "%@ labels remain (was %@) · Turns reassigned %@"),
                                        activity.count(.all).formatted(), changes.before.formatted(), changes.changed.formatted()))
                                .fontWeight(.medium)
                            if note.canUndoRegroup {
                                Text(String(localized: "Regrouped locally by voice.")).foregroundStyle(.secondary)
                            } else if activity.count(.all) == note.speakers.count, let counts = note.speakerBreakdown {
                                Text(String(format: String(localized: "Voice groups %@ · Uncertain %@ · Conflicts %@ · Skipped %@"),
                                            counts.groups.formatted(), counts.uncertain.formatted(),
                                            counts.conflicts.formatted(), counts.skipped.formatted()))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(String(localized: "Labels keep their original numbers after a merge."))
                                    .foregroundStyle(.secondary)
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button(String(format: String(localized: "First change · %@"), ClockText.time(changes.first.start))) {
                            app.findText = ""
                            app.revealLine = changes.first.id
                        }.buttonStyle(.link).fixedSize()
                        if note.canUndoRegroup {
                            Button(String(localized: "Restore previous version")) { app.restoreTranscript(note.id) }
                                .disabled(app.busy[note.id] != nil || note.state == .recording)
                                .help(String(localized: "Restore version before regrouping"))
                        }
                    }.font(.callout).padding(.bottom, 9)
                }
                transcript(lines)
            }
        }
        .onChange(of: group) { _, _ in speaker = nil }
        .onChange(of: note.id) { reviewFilter = nil }
        .onChange(of: note.canUndoAudit) { reviewFilter = nil }
        .onChange(of: app.revealLine) { if app.revealLine != nil { reviewFilter = nil } }
        .onChange(of: people) { _, _ in if selection == nil { speaker = nil } }
        .sheet(isPresented: $showingChecks) { VoiceCheckSheet(app: app, id: note.id) }
        .onChange(of: app.voiceAudit?.id) {
            if let ready = app.voiceAudit, ready.source.id == note.id, app.selectedID == note.id,
               app.tab == .transcript, app.sheet == nil, !showingChecks { audit = ready }
        }
        .sheet(item: $audit) { VoiceAuditSheet(app: app, session: $0) }
    }

    private func reviewedLines(_ visible: [Utterance]) -> [Utterance] {
        guard let reviewFilter, let report = note.auditRematch else { return visible }
        let selected = reviewFilter == .corrections ? report.changed : report.uncertain
        return visible.filter { selected.contains($0.id) }
    }

    private func reviewButton(_ kind: ReviewFilter, _ title: String, _ count: Int) -> some View {
        Toggle(isOn: Binding(get: { reviewFilter == kind }, set: { on in
            reviewFilter = on ? kind : nil
            if on { speaker = nil; group = .all; app.findText = "" }
        })) {
            Label(String(format: title, count.formatted()),
                  systemImage: reviewFilter == kind ? "checkmark.circle.fill" : "line.3.horizontal.decrease.circle")
        }.toggleStyle(.button).controlSize(.small).disabled(count == 0)
            .help(String(localized: "Filter transcript. Click again to show all turns."))
    }

    private func transcript(_ lines: [Utterance]) -> some View {
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if lines.isEmpty && live == nil {
                        if note.utterances.isEmpty && !note.tracks.isEmpty {
                            ContentUnavailableView {
                                Label(String(localized: "Your audio is ready"), systemImage: "waveform")
                            } description: {
                                Text(String(localized: "Choose a speech engine or an audio model to create a transcript."))
                            } actions: {
                                Button(String(localized: "Transcribe…")) { app.sheet = .transcribe(note.id) }.buttonStyle(.glassProminent)
                                    .disabled(app.busy[note.id] != nil)
                            }.padding(.top, 40)
                        } else if group == .voices && activity.count(.noise) > 0 && activity.count(.voices) == 0 {
                            ContentUnavailableView {
                                Label(String(localized: "All speakers are marked as noise."), systemImage: "speaker.slash")
                            } actions: {
                                Button(String(localized: "Show noise")) { group = .noise }
                            }
                        } else {
                            ContentUnavailableView(note.utterances.isEmpty ? String(localized: "No transcript") : String(localized: "No results"),
                                                   systemImage: "text.magnifyingglass")
                        }
                    }
                    ForEach(lines) { line in
                        TranscriptLine(app: app, note: note, line: line, focused: pointed == line.id,
                                       short: activity.shorts.contains(line.id))
                            .id(line.id)
                    }
                    if let live {
                        LiveCaptionTail(app: app, live: live, empty: note.utterances.isEmpty)
                    }
                    Color.clear.frame(height: 8).id("end")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            // A partial recognition result can change many times without adding
            // a line. Let the scroll view follow height changes, not every word.
            .defaultScrollAnchor(follow && live != nil ? .bottom : nil, for: .sizeChanges)
            .onAppear { focus(reader) }
            .onChange(of: app.revealLine) { _, id in
                if id != nil && app.tab == .transcript { focus(reader) }
            }
            .onChange(of: note.utterances.last?.id) { _, _ in
                if follow && live != nil { reader.scrollTo("end") }
            }
            .onChange(of: follow) { _, enabled in
                if enabled && live != nil { reader.scrollTo("end") }
            }
            .onChange(of: app.tab == .transcript ? app.player.second : nil) { previous, t in
                guard previous != nil, let t, follow, app.player.playing, app.player.meetingID == note.id else { return }
                if let line = lines.last(where: { $0.start <= Double(t) && Double(t) < $0.end }), line.id != pointed {
                    pointed = line.id
                    withAnimation { reader.scrollTo(line.id, anchor: .center) }
                }
            }
        }
    }

    private func focus(_ reader: ScrollViewProxy) {
        if let id = app.revealLine {
            speaker = nil
            if let line = note.utterances.first(where: { $0.id == id }) {
                if activity.shorts.contains(line.id) {
                    if group != .all && group != .voices { group = .short }
                } else if group == .short {
                    group = activity.revealing(line.speaker, from: .voices)
                } else {
                    group = activity.revealing(line.speaker, from: group)
                }
            }
            app.revealLine = nil
            pointed = id
            Task { @MainActor in
                await Task.yield()
                reader.scrollTo(id, anchor: .center)
            }
        } else if follow && live != nil { reader.scrollTo("end") }
    }
}

private struct TranscriptSearch: View {
    @Bindable var app: Workspace
    @FocusState private var searching: Bool

    var body: some View {
        TextField(String(localized: "Find in transcript"), text: $app.findText)
            .textFieldStyle(.plain)
            .focused($searching)
            .onChange(of: app.tab) { _, tab in
                if tab != .transcript { searching = false }
            }
    }
}

private struct LiveCaptionTail: View {
    let app: Workspace
    let live: LiveSession
    let empty: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(AudioSource.allCases, id: \.self) { source in
                if let interim = live.interim[source] {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: source == .microphone ? "mic.fill" : "speaker.wave.2.fill")
                            .foregroundStyle(.tint)
                        Text(interim).font(.system(size: 15)).foregroundStyle(.secondary)
                    }.padding(12)
                }
            }
            if live.delivering, let journal = live.journal, !live.clipSeconds.isEmpty {
                HStack(spacing: 10) {
                    Text(String(format: String(localized: "Transcribing in batches · up to %@ per clip"),
                                CapturePlan.intervalLabel(live.clipSeconds)))
                        .foregroundStyle(.secondary)
                    RequestActivityButton(journal: journal) { app.sheet = .requestDetails(live.id) }
                }.font(.callout).padding(10)
            } else if empty && live.interim.isEmpty {
                Text(live.clips == nil && live.settings.liveCaptions
                         && live.settings.workflow.liveEngine == .device && app.speechStatus == .installed
                     ? String(localized: "Waiting for speech…") : String(localized: "Audio is being saved on this Mac."))
                    .foregroundStyle(.secondary).padding(10)
            }
        }
    }
}

// Scrolling under a stationary pointer should only repaint the background.
private struct LineHighlight: ViewModifier {
    let focused: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content.background(focused ? Color.accentColor.opacity(0.10) : hovering ? Color.primary.opacity(0.035) : .clear,
                           in: .rect(cornerRadius: 12))
            .onHover { hovering = $0 }
    }
}

private struct TranscriptLine: View {
    let app: Workspace
    let note: Meeting
    let line: Utterance
    let focused: Bool
    let short: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                if short {
                    Button { app.sheet = .editLine(note.id, line.id) } label: {
                        Label(String(localized: "Short turn"), systemImage: "text.bubble")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                    }.buttonStyle(.plain)
                        .disabled(app.busy[note.id] != nil)
                        .help(String(localized: "Up to two characters in under 1.5 seconds, or a standalone acknowledgement or unclear marker. Click to assign a speaker."))
                } else {
                    SpeakerButton(note: note, id: line.speaker, app: app, compact: true, line: line.id)
                }
                if note.tracks.isEmpty {
                    if note.duration > 0 || note.transcriptClockStart != nil {
                        Text(note.transcriptTime(line.start)).foregroundStyle(.secondary).font(.caption.monospacedDigit())
                    }
                } else {
                    Button(ClockText.time(line.start)) { app.play(note, from: line.start) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).font(.system(.caption, design: .monospaced))
                        .help(String(localized: "Play from here"))
                }
                if let issue = line.voiceIssue {
                    Text(issue.title).foregroundStyle(.orange).font(.caption)
                } else if line.overlap { Text(String(localized: "Overlap")).foregroundStyle(.orange).font(.caption) }
                if line.edited { Text(String(localized: "Edited")).foregroundStyle(.tertiary).font(.caption) }
                Spacer()
                SmallAction(title: String(localized: "Bookmark"), symbol: "bookmark") {
                    app.addBookmark(note.id, at: line.start, text: String(line.text.prefix(60)))
                }
                SmallAction(title: String(localized: "Edit words or speaker"), symbol: "pencil") { app.sheet = .editLine(note.id, line.id) }
                    .disabled(app.busy[note.id] != nil || note.state == .recording)
            }
            Text(line.text).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 10).padding(.horizontal, 12)
        .modifier(LineHighlight(focused: focused))
        .contextMenu {
            Button(String(localized: "Copy")) { app.copy(line.text) }
            Button(String(localized: "Edit…")) { app.sheet = .editLine(note.id, line.id) }
                .disabled(app.busy[note.id] != nil || note.state == .recording)
            if !short, let person = note.speaker(line.speaker) {
                MixedAction(app: app, note: note, speaker: person)
                NoiseAction(app: app, note: note, speaker: person)
            }
            if line.start > 0 && line.start < note.duration && !note.tracks.isEmpty && note.state != .recording {
                Button(String(localized: "Split here…"), systemImage: "scissors") {
                    app.player.pause()
                    app.sheet = .splitRecording(note.id, line.start)
                }.disabled(app.busy[note.id] != nil)
            }
            Button(String(localized: "Add to my notes")) {
                app.change(note.id) { note in
                    if !note.notes.isEmpty { note.notes += "\n" }
                    let label = short ? String(localized: "Short turn") : note.label(line.speaker)
                    note.notes += "[\(note.transcriptTime(line.start))] \(label): \(line.text)"
                }
            }
        }
    }
}
