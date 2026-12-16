import FinchEngine
import SwiftUI

private struct MeetingActionLabel: View {
    let text: String
    let symbol: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
        }.foregroundStyle(scheme == .dark ? Color.white : Color.black)
    }
}

struct MeetingDetail: View {
    @Bindable var app: Workspace
    let note: Meeting
    private struct Replacement {
        let source: Meeting
        let job: RecordingWorkflow
    }
    @State private var replacement: Replacement?
    private var live: LiveSession? { app.session?.id == note.id ? app.session : nil }
    private var busy: Bool { app.busy[note.id] != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.bottom, 16)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    tabs
                    Spacer(minLength: 0)
                    actions
                }
                VStack(alignment: .leading, spacing: 10) {
                    tabs
                    actions
                }
            }.controlSize(.large).padding(.bottom, 15)
            if let message = app.busy[note.id] {
                JobStatus(app: app, id: note.id, text: message).padding(.bottom, 12)
            }
            if !note.warnings.isEmpty {
                IssuesView(app: app, note: note).padding(.bottom, 10)
            }
            if let live { CaptureControls(app: app, live: live).padding(.bottom, 12) }
            Divider()
            Group {
                switch app.tab {
                case .summary: SummaryView(app: app, note: note)
                case .transcript: TranscriptView(app: app, note: note, live: live)
                case .notes: Notepad(app: app, note: note, live: live)
                case .ask: AskView(app: app, note: note)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !note.tracks.isEmpty && live == nil {
                PlaybackBar(app: app, note: note, player: app.player).padding(.vertical, 12)
            }
        }
        .padding(.horizontal, 30).padding(.top, 18)
        .frame(maxWidth: 925, maxHeight: .infinity)
        .confirmationDialog(String(localized: "Replace the saved transcript and summary?"),
                            isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } }),
                            titleVisibility: .visible, presenting: replacement) { plan in
            Button(plan.job.label) { app.runWorkflow(plan.source, job: plan.job) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { plan in
            Text(plan.job.help + " " + String(localized: "Restore the previous version from the More menu."))
        }
    }

    private var tabs: some View {
        Picker(String(localized: "Page"), selection: $app.tab) {
            ForEach(MeetingTab.allCases) { tab in Text(NSLocalizedString(tab.rawValue, comment: "")).tag(tab) }
        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 380)
    }

    private var actions: some View {
        HStack(spacing: 9) {
            if live == nil && !app.demo && !note.tracks.isEmpty && note.state != .recording {
                workflowButton
            }
            if live == nil && !(app.tab == .transcript && app.previews[note.id] != nil) {
                if app.tab == .transcript && !note.tracks.isEmpty {
                    Button { app.sheet = .transcribe(note.id) } label: {
                        MeetingActionLabel(text: String(localized: "Transcribe"), symbol: "waveform")
                    }.buttonStyle(.glass).disabled(busy)
                } else if app.tab != .ask {
                    Button { app.sheet = .recap(note.id) } label: {
                        MeetingActionLabel(text: String(localized: "Summarize"), symbol: "sparkles")
                    }.buttonStyle(.glass).disabled(busy)
                }
            }
        }.fixedSize()
    }

    private var workflowButton: some View {
        let job = RecordingWorkflow(note, settings: app.preferences)
        return Button {
            if job.replace { replacement = Replacement(source: note, job: job) }
            else { app.runWorkflow(note, job: job) }
        } label: {
            MeetingActionLabel(text: job.label, symbol: "play.fill")
        }
        .buttonStyle(.glass).controlSize(.large).fixedSize().help(job.help).disabled(busy)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 11) {
                SourceBadge(note: note, size: 43)
                VStack(alignment: .leading, spacing: 5) {
                    Button { app.sheet = .organize(note.id) } label: {
                        Text(note.title).font(.system(size: 25, weight: .bold)).multilineTextAlignment(.leading).lineLimit(2)
                    }.buttonStyle(.plain).help(String(localized: "Edit title, tags and privacy"))
                    HStack(spacing: 6) {
                        Text(note.displaySource)
                        Text("·")
                        Text(note.startedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                        if note.duration > 0 && live == nil { Text("·"); Text(note.shortDuration) }
                        if note.localOnly { Image(systemName: "lock.fill").help(String(localized: "Private meeting")) }
                        if app.agentStatus && note.agentReadable { Image(systemName: "terminal").help(String(localized: "Shared with local agents")) }
                    }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if note.tags.count > 0 {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            ForEach(note.tags.prefix(2), id: \.self) { tag in
                                Button(tag) { app.selectedTag = tag; app.filter = note.archived ? .archive : .recent }
                                    .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    .lineLimit(1).padding(.vertical, 5).padding(.horizontal, 8)
                                    .background(.quaternary.opacity(0.65), in: .capsule)
                            }
                        }
                        SmallAction(title: String(localized: "Edit tags"), symbol: "tag") { app.sheet = .organize(note.id) }
                    }.frame(maxWidth: 160, alignment: .trailing)
                }
            }
            if !note.speakers.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(note.speakers) { SpeakerButton(note: note, id: $0.id, app: app) }
                        if note.speakers.contains(where: \.needsName) && live == nil && !busy {
                            Text(String(localized: "Click a speaker to name them")).font(.caption).foregroundStyle(.secondary).padding(.leading, 3)
                        }
                    }.padding(.vertical, 1)
                }.scrollIndicators(.hidden)
            }
        }
    }
}

struct JobStatus: View {
    let app: Workspace
    let id: UUID
    let text: String
    var body: some View {
        let started = app.voiceComparisonStarted[id]
        HStack {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).lineLimit(started == nil ? 1 : 2)
                .accessibilityAddTraits(.updatesFrequently)
            Spacer(minLength: 6)
            if let started {
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                    Text(started, style: .timer).monospacedDigit()
                }.font(.callout).foregroundStyle(.secondary).fixedSize()
                    .help(String(localized: "Elapsed time for this voice comparison"))
            }
            Button(String(localized: "Cancel")) { app.cancel(id) }.buttonStyle(.link).fixedSize()
        }
    }
}

private struct IssuesView: View {
    let app: Workspace
    let note: Meeting
    @State private var expanded = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            ScrollView {
                Text(expanded ? note.warnings.joined(separator: "\n") : note.warnings.last ?? "")
                    .font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: expanded ? 104 : 35)
            if note.warnings.count > 1 {
                Button(expanded ? String(localized: "Less") : String(format: String(localized: "All (%@)"), "\(note.warnings.count)")) { expanded.toggle() }.buttonStyle(.link)
            }
            SmallAction(title: String(localized: "Dismiss warnings"), symbol: "xmark") { app.change(note.id) { $0.warnings = [] } }
        }.padding(9).background(.orange.opacity(0.09), in: .rect(cornerRadius: 10))
    }
}

struct SummaryView: View {
    let app: Workspace
    let note: Meeting
    private var editable: Bool { app.busy[note.id] == nil && note.state != .recording }

    var body: some View {
        if note.recap.isEmpty && note.bookmarks.isEmpty {
            ContentUnavailableView {
                Label(note.state == .recording ? String(localized: "Recording in progress") : String(localized: "No summary yet"), systemImage: "text.alignleft")
            } description: {
                Text(emptyMessage).frame(maxWidth: 340)
            } actions: {
                if editable {
                    HStack {
                        if !note.tracks.isEmpty && note.utterances.isEmpty {
                            Button(String(localized: "Transcribe…")) { app.sheet = .transcribe(note.id) }.buttonStyle(.glassProminent)
                        }
                        Button(String(localized: "Write a summary")) { app.sheet = .editRecap(note.id) }
                        Button(String(localized: "Add a task")) { app.sheet = .editItem(note.id, nil) }
                    }
                }
            }
        } else {
            let groups = Dictionary(grouping: note.recap.items, by: \.kind)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Heading(text: String(localized: "Overview"), icon: "text.alignleft", color: .blue)
                        Spacer()
                        if !note.recap.generatedBy.isEmpty {
                            let name = note.recap.automaticTemplate.map { NSLocalizedString($0, comment: "") + " · " } ?? ""
                            Text(name + note.recap.generatedBy).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(name + note.recap.generatedBy)
                        }
                        SmallAction(title: String(localized: "Edit overview"), symbol: "pencil") { app.sheet = .editRecap(note.id) }.disabled(!editable)
                        SmallAction(title: String(localized: "Copy summary"), symbol: "doc.on.doc") { app.copy(note.summaryText) }.disabled(note.recap.isEmpty)
                    }
                    if !note.utterances.isEmpty && note.recap.generatedBy == String(localized: "Local excerpts") {
                        Hint(String(localized: "Local excerpts use keywords from the transcript. Choose Summarize to generate a model recap from the existing text."))
                    }
                    if !note.recap.overview.isEmpty {
                        MentionText(app: app, note: note, text: note.recap.overview)
                            .font(.system(size: 15)).lineSpacing(5).padding(.top, -3)
                    }
                    ForEach(ItemKind.allCases) { kind in
                        if let group = groups[kind] {
                            Section {
                                ForEach(group) { item in RecapRow(app: app, note: note, item: item) }
                            } header: {
                                Heading(text: kind.title, icon: kind.icon, color: kind.tint).padding(.top, 9)
                            }
                        }
                    }
                    if !note.bookmarks.isEmpty { BookmarksView(app: app, note: note).padding(.top, 9) }
                    HStack {
                        Button { app.sheet = .editItem(note.id, nil) } label: {
                            MeetingActionLabel(text: String(localized: "Add an item"), symbol: "plus")
                        }.disabled(!editable)
                        Spacer()
                        Button { app.copy(note.followUp) } label: {
                            MeetingActionLabel(text: String(localized: "Copy follow-up"), symbol: "envelope")
                        }.disabled(note.recap.isEmpty)
                    }.buttonStyle(.glass).padding(.top, 9)
                }.padding(.vertical, 18).padding(.horizontal, 2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var emptyMessage: String {
        if note.state == .recording { return String(localized: "Check the live transcript or jot down your own notes while you listen.") }
        if !note.tracks.isEmpty && note.utterances.isEmpty { return String(localized: "Your recording is saved. Transcribe it or use an audio model to write a summary.") }
        return String(localized: "Add notes and click Summarize, or write your own overview and next steps.")
    }
}

extension ItemKind {
    var icon: String {
        switch self {
        case .action: "checklist"
        case .decision: "checkmark.seal"
        case .question: "questionmark.bubble"
        case .risk: "exclamationmark.triangle"
        case .topic: "lightbulb"
        }
    }
    var tint: Color {
        switch self {
        case .action: .blue
        case .decision: .teal
        case .question: .purple
        case .risk: .orange
        case .topic: .yellow
        }
    }
}
