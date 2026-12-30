import AppKit
import FinchEngine
import SwiftUI

struct LibraryWindow: View {
    @Bindable var app: Workspace
    @Environment(\.openWindow) private var open

    var body: some View {
        Group {
            if let error = app.launchFailure {
                ContentUnavailableView {
                    Label(String(localized: "Couldn’t open this library"), systemImage: "lock.trianglebadge.exclamationmark")
                } description: { Text(error) } actions: {
                    Button(String(localized: "Retry"), action: app.bootstrap).buttonStyle(.glassProminent)
                }
            } else {
                NavigationSplitView {
                    LibrarySidebar(app: app)
                        .navigationSplitViewColumnWidth(min: 228, ideal: 268, max: 380)
                } detail: {
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .toolbar { controls }
                        .overlay(alignment: .bottom) {
                            if let text = app.banner {
                                BannerView(text: text, icon: app.bannerIcon).padding(.bottom, 28).transition(.opacity)
                            }
                        }.animation(.easeInOut(duration: 0.18), value: app.banner)
                }
                .navigationSplitViewStyle(.balanced)
                .dropDestination(for: URL.self) { urls, _ in
                    guard urls.allSatisfy(\.isFileURL), app.sheet == nil else { return false }
                    app.importURLs(urls)
                    return true
                }
            }
        }
        .frame(minWidth: 850, minHeight: 610)
        .onAppear {
            let action = open
            app.openWindow = { action(id: "library") }
            app.bootstrap()
            #if DEBUG
            PreviewCapture.run(app)
            #endif
        }
        .sheet(item: $app.sheet) { item in
            SheetView(app: app, item: item)
                .preferredColorScheme(app.preferences.theme.scheme)
                .messages(app, sheet: true)
        }
        .messages(app, sheet: false)
    }

    @ViewBuilder private var detail: some View {
        switch app.destination {
        case .meeting(let id):
            if let note = app.meeting(id) {
                // Keep the detail column and its toolbar mounted across selections.
                // Meeting-specific editors and lists own their own identity.
                MeetingDetail(app: app, note: note)
            } else { HomeView(app: app) }
        case .tasks: FollowUps(app: app)
        case .calendar: AgendaView(app: app)
        case .ask: AskView(app: app, note: nil)
        case .library, nil: HomeView(app: app)
        }
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        ToolbarSpacer(.flexible)
        if let note = app.selected {
            ToolbarItemGroup {
                Button(note.pinned ? String(localized: "Unpin") : String(localized: "Pin"), systemImage: note.pinned ? "pin.fill" : "pin") {
                    app.change(note.id) { $0.pinned.toggle() }
                }.help(note.pinned ? String(localized: "Unpin meeting") : String(localized: "Pin meeting"))
                Menu(String(localized: "Share"), systemImage: "square.and.arrow.up") {
                    ExportMenu(app: app, note: note)
                }.help(String(localized: "Copy or export"))
                Menu(String(localized: "More"), systemImage: "ellipsis") {
                    MeetingMenu(app: app, note: note)
                }.help(String(localized: "Meeting actions"))
            }
            ToolbarSpacer(.fixed)
        }
        ToolbarItemGroup {
            Menu(String(localized: "New"), systemImage: "square.and.pencil") {
                Button(String(localized: "New Note"), systemImage: "note.text", action: app.newNote)
                Button(String(localized: "Import Files…"), systemImage: "square.and.arrow.down", action: app.importPanel)
                Button(String(localized: "Import Transcript…"), systemImage: "text.page") { app.sheet = .importTranscript }
            }.help(String(localized: "New note or import"))
        }
        ToolbarSpacer(.fixed)
        ToolbarItem(placement: .primaryAction) {
            if let live = app.session {
                Button {
                    app.show(live.id, tab: .transcript)
                } label: {
                    Label(live.clockText, systemImage: live.phase == .paused ? "pause.fill" : "record.circle")
                        .monospacedDigit().foregroundStyle(.red)
                }.help(String(localized: "Show recording"))
            } else {
                Button(String(localized: "Record"), systemImage: "record.circle") { app.setupRecording() }
                    .labelStyle(.titleAndIcon).tint(.accentColor).buttonStyle(.glassProminent).help(String(localized: "Set up a recording (⇧⌘R)"))
            }
        }
    }
}

private extension View {
    func messages(_ app: Workspace, sheet: Bool) -> some View {
        let notice = Binding<Notice?>(get: { (app.sheet != nil) == sheet ? app.notice : nil },
                                      set: { if $0 == nil { app.notice = nil } })
        let action = Binding<DestructiveAction?>(get: { (app.sheet != nil) == sheet ? app.confirmation : nil },
                                                set: { if $0 == nil { app.confirmation = nil } })
        return self.alert(item: notice) { item in
            Alert(title: Text("Voxwing"), message: Text(item.message), dismissButton: .default(Text(String(localized: "OK"))))
        }
        .confirmationDialog(action.wrappedValue?.title ?? "", isPresented: Binding(
            get: { action.wrappedValue != nil }, set: { if !$0 { action.wrappedValue = nil } }),
            titleVisibility: .visible, presenting: action.wrappedValue) { item in
                Button(String(localized: "Confirm"), role: .destructive) { app.destroy(item) }
                Button(String(localized: "Cancel"), role: .cancel) {}
            }
    }
}

struct LibrarySidebar: View {
    @Bindable var app: Workspace
    @FocusState private var searching: Bool
    @State private var multiple: Set<Destination> = []
    @State private var collapsed: Set<String> = []

    private var mode: LibraryOrganization.Mode { app.organization.current.mode }

    @ViewBuilder private func rows(_ notes: [Meeting]) -> some View {
        ForEach(notes) { note in
            MeetingRow(note: note, busy: app.busy[note.id] != nil)
                .tag(Destination.meeting(note.id))
        }
    }

    private var organizer: some View {
        Button {
            app.sheet = .organizeLibrary
        } label: {
            Label(String(localized: "AI organize"), systemImage: "sparkles")
                .font(.callout.weight(.medium)).fixedSize()
        }
        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
        .disabled(app.busy[app.organizationJob] != nil || app.demo || app.organizationStorageError)
        .help(String(localized: "Organize meetings with AI"))
    }

    private func expanded(_ id: String) -> Binding<Bool> {
        Binding(get: { !collapsed.contains(id) }, set: { value in
            if value { collapsed.remove(id) } else { collapsed.insert(id) }
        })
    }

    private var selection: Binding<Set<Destination>> {
        Binding(get: {
            if multiple.count > 1, let current = app.destination, multiple.contains(current) { return multiple }
            return Set([app.destination].compactMap { $0 })
        }, set: { values in
            let rows = values.filter { if case .meeting = $0 { true } else { false } }
            multiple = rows.count == values.count ? rows : []
            if values.count <= 1 { app.destination = values.first }
            else if let current = app.destination, !rows.contains(current) { app.destination = rows.first }
        })
    }

    var body: some View {
        let visible = app.visible
        let groups = app.organization.groups(visible)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(String(localized: "Search meetings"), text: $app.query).textFieldStyle(.plain)
                    .focused($searching).onSubmit {
                        if let first = groups.first?.meetings.first ?? visible.first {
                            if let group = groups.first { collapsed.remove(group.id) }
                            app.show(first.id)
                        }
                    }
                if !app.query.isEmpty {
                    Button(String(localized: "Clear"), systemImage: "xmark.circle.fill") { app.query = "" }
                        .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                } else {
                    Text("⌘F").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(.quaternary.opacity(0.7), in: .rect(cornerRadius: 10))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background { Button(String(localized: "Search")) { searching = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
            List(selection: selection) {
                Section {
                    Label(String(localized: "Home"), systemImage: "house").tag(Destination.library)
                    // A badge outside the tag can hide the selection value from macOS List.
                    Label(String(localized: "Next steps"), systemImage: "checklist")
                        .badge(app.openActionCount)
                        .tag(Destination.tasks)
                    Label(String(localized: "Upcoming"), systemImage: "calendar").tag(Destination.calendar)
                    Label(String(localized: "Ask Voxwing"), systemImage: "sparkles").tag(Destination.ask)
                }.font(.body.weight(.medium))
                Section {
                    if let status = app.busy[app.organizationJob] {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(status).lineLimit(1).font(.callout)
                            Spacer(minLength: 0)
                            Button(String(localized: "Cancel")) { app.cancel(app.organizationJob) }
                                .buttonStyle(.link)
                        }
                    }
                    if !app.organization.current.labels.isEmpty {
                        Picker(String(localized: "Group meetings by"), selection: Binding(
                            get: { mode }, set: { app.setGrouping($0) })) {
                            ForEach(LibraryOrganization.Mode.allCases, id: \.self) { value in
                                Text(value.title).tag(value)
                            }
                        }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
                    }
                    if let tag = app.selectedTag {
                        Button(tag, systemImage: "xmark.circle.fill") { app.selectedTag = nil }
                            .buttonStyle(.plain).foregroundStyle(.tint)
                    }
                    if mode == .date { rows(visible) }
                    if visible.isEmpty {
                        Text(app.query.isEmpty ? String(localized: "No meetings here") : String(localized: "No results"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text(app.filter == .recent ? String(localized: "Meetings") : NSLocalizedString(app.filter.rawValue, comment: ""))
                        Spacer()
                        organizer
                        Menu(String(localized: "Filter"), systemImage: app.filter == .recent && app.selectedTag == nil
                             ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") {
                            Picker(String(localized: "Collection"), selection: $app.filter) {
                                ForEach(CollectionFilter.allCases) { Text(NSLocalizedString($0.rawValue, comment: "")).tag($0) }
                            }.pickerStyle(.inline)
                            if !app.tags.isEmpty {
                                Divider()
                                Picker(String(localized: "Tag"), selection: $app.selectedTag) {
                                    Text(String(localized: "All tags")).tag(String?.none)
                                    ForEach(app.tags, id: \.self) { Text($0).tag(Optional($0)) }
                                }
                            }
                            if app.organization.previous != nil {
                                Divider()
                                Button(String(localized: "Undo AI organization"), systemImage: "arrow.uturn.backward") {
                                    app.undoOrganization()
                                }.disabled(app.busy[app.organizationJob] != nil)
                            }
                        }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(String(localized: "Filter by collection or tag"))
                    }
                }
                ForEach(groups) { group in
                    Section(isExpanded: expanded(group.id)) {
                        rows(group.meetings)
                    } header: {
                        HStack(spacing: 6) {
                            Image(systemName: mode == .project ? "folder" : "square.grid.2x2")
                            Text(group.title).lineLimit(1).help(group.title)
                            Text(group.meetings.count.formatted()).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            }.listStyle(.sidebar)
            .onChange(of: app.query) { _, _ in collapsed.removeAll() }
            .onChange(of: app.organization.current.labels) { _, _ in collapsed.removeAll() }
            .contextMenu(forSelectionType: Destination.self) { targets in
                let ids = visible.compactMap { targets.contains(.meeting($0.id)) ? $0.id : nil }
                if ids.count > 1 {
                    Button(String(localized: "Merge recordings"), systemImage: "rectangle.stack.badge.plus") {
                        multiple = []
                        app.sheet = .joinRecordings(ids)
                    }
                } else if let id = ids.first, let note = app.meeting(id) {
                    MeetingMenu(app: app, note: note)
                }
            }
            .onChange(of: app.destination) { _, next in
                if let next, !multiple.contains(next) { multiple = [] }
            }
            HStack(spacing: 8) {
                BrandMark(size: 28)
                Text("Voxwing").font(.headline)
                Spacer()
                SmallAction(title: String(localized: "Settings"), symbol: "gearshape") { app.sheet = .settings(.general) }
            }.padding(.horizontal, 14).padding(.vertical, 10)
        }
    }
}

struct MeetingRow: View {
    let note: Meeting
    var busy = false
    var body: some View {
        HStack(spacing: 9) {
            SourceBadge(note: note, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(note.title).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 5) {
                    Text(note.startedAt.formatted(.dateTime.month(.abbreviated).day()))
                    if note.duration > 0 { Text("·"); Text(note.shortDuration) }
                    if note.localOnly { Image(systemName: "lock.fill").imageScale(.small) }
                }.foregroundStyle(.secondary).font(.caption).lineLimit(1)
            }
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.mini) }
            else if note.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
        }.padding(.vertical, 5).contentShape(Rectangle())
    }
}

struct MeetingMenu: View {
    let app: Workspace
    let note: Meeting
    var body: some View {
        Button(String(localized: "Meeting Details…"), systemImage: "pencil") { app.sheet = .organize(note.id) }
        Button(String(localized: "Edit meeting groups"), systemImage: "folder") {
            app.sheet = .classifyMeeting(note.id)
        }.disabled(app.busy[app.organizationJob] != nil || app.organizationStorageError || note.state == .recording)
        Button(String(localized: "AI request details…"), systemImage: "chart.bar.xaxis") {
            app.sheet = .requestDetails(note.id)
        }
        Button(note.pinned ? String(localized: "Unpin") : String(localized: "Pin"), systemImage: note.pinned ? "pin.slash" : "pin") {
            app.change(note.id) { $0.pinned.toggle() }
        }
        Button(note.archived ? String(localized: "Move to Recent") : String(localized: "Archive"), systemImage: "archivebox") {
            app.change(note.id) { $0.archived.toggle() }
        }.disabled(note.state == .recording)
        Divider()
        Group {
            Button(String(localized: "Summarize…"), systemImage: "sparkles") { app.sheet = .recap(note.id) }
            if !note.tracks.isEmpty {
                RecordingMenu(app: app, note: note)
                Button(String(localized: "Transcribe…"), systemImage: "waveform") { app.sheet = .transcribe(note.id) }
                if !note.utterances.isEmpty {
                    Button(String(localized: "Add voices from meeting"), systemImage: "person.crop.circle.badge.plus") {
                        app.sheet = .enrollVoices(note.id)
                    }.disabled(app.demo || app.voiceStorageError)
                    Button(String(localized: "Align speakers across clips…"), systemImage: "person.2") {
                        app.sheet = .mergeSpeakers(note.id)
                    }.disabled(app.demo || note.speakers.count < 2)
                    Button(String(localized: "Refresh from voice contacts"), systemImage: "arrow.triangle.2.circlepath") {
                        app.rematchVoices(note.id)
                    }.disabled(!app.preferences.matchVoices || !app.installed.contains(.speakers) ||
                               app.knownVoices.isEmpty || app.demo)
                    Button(String(localized: "Regroup by voice…"), systemImage: "arrow.triangle.branch") {
                        app.sheet = .regroupVoices(note.id)
                    }.disabled(app.demo || app.screenLocked || app.voiceStorageError)
                    Button(String(localized: "Detect background noise"), systemImage: "speaker.slash") {
                        app.scanBackgroundNoise(note.id)
                    }.disabled(app.demo || app.screenLocked || app.voiceStorageError || app.busy[note.id] != nil || note.state == .recording)
                }
            }
            if note.hasRepeatedVoiceHints {
                Button(String(localized: "Merge speakers matching the same voice"), systemImage: "person.2.fill") {
                    app.consolidateExistingVoices(note.id)
                }.disabled(app.knownVoices.isEmpty || app.voiceStorageError || app.demo || app.screenLocked)
            }
            if note.voiceChecks?.isEmpty == false || note.speakers.contains(where: { $0.voiceSuggestion == true }) ||
                note.utterances.contains(where: { $0.shortAttribution == .verified }) {
                Button(String(localized: "Clear voice matches for this meeting"), systemImage: "person.crop.circle.badge.minus") {
                    app.change(note.id) { $0.resetVoiceMatches() }
                }.disabled(app.busy[note.id] != nil || note.state == .recording)
            }
            if note.previousRecap != nil {
                Button(String(localized: "Restore Previous Summary"), systemImage: "arrow.uturn.backward") {
                    app.change(note.id) { $0.restoreRecap() }
                }
            }
            if note.previousTranscript != nil {
                Button(note.auditRematch != nil ? String(localized: "Undo review & rematch") :
                       note.canUndoAudit ? String(localized: "Undo listening review") :
                       note.canUndoRegroup ? String(localized: "Restore version before regrouping") :
                       String(localized: "Restore Previous Transcript and Summary"), systemImage: "clock.arrow.circlepath") {
                    app.restoreTranscript(note.id)
                }
            }
        }.disabled(note.state == .recording || app.busy[note.id] != nil)
        Menu(String(localized: "Copy and Export"), systemImage: "square.and.arrow.up") { ExportMenu(app: app, note: note) }
        Divider()
        Group {
            if !note.tracks.isEmpty && note.recordingEdit == nil && !app.isRecordingSource(note.id) {
                Button(String(localized: "Delete Audio…"), systemImage: "waveform.slash", role: .destructive) { app.confirmation = .audio(note.id) }
            }
            Button(String(localized: "Delete Meeting…"), systemImage: "trash", role: .destructive) { app.confirmation = .note(note.id) }
        }.disabled(note.state == .recording || app.busy[note.id] != nil)
    }
}

struct ExportMenu: View {
    let app: Workspace
    let note: Meeting
    var body: some View {
        Button(String(localized: "Copy Summary"), systemImage: "doc.on.doc") { app.copy(note.summaryText) }.disabled(note.recap.isEmpty)
        Button(String(localized: "Copy Transcript"), systemImage: "quote.bubble") { app.copy(note.export(.text)) }.disabled(note.utterances.isEmpty)
        Button(String(localized: "Copy Follow-up Draft"), systemImage: "envelope") { app.copy(note.followUp) }.disabled(note.recap.isEmpty)
        Divider()
        if !note.tracks.isEmpty && note.state != .recording {
            Button(String(localized: "Export audio…"), systemImage: "waveform") {
                app.exportRecording(note)
            }.disabled(app.busy[note.id] != nil)
        }
        ForEach(ExportFormat.allCases) { format in
            Button(format.title + "…") { app.export(note, format: format) }
                .disabled([.text, .srt, .vtt].contains(format) && note.utterances.isEmpty)
        }
    }
}

extension Meeting {
    var followUp: String {
        var lines = [String(localized: "Subject: ") + title + String(localized: " — follow-up"), "", String(localized: "Here’s what we covered on ") + startedAt.formatted(date: .abbreviated, time: .omitted) + ".", ""]
        if let text = recap.overview.nonEmpty { lines += [render(text), ""] }
        for kind in [ItemKind.decision, .action, .question] {
            let items = recap.items.filter { $0.kind == kind && !$0.done }
            if items.isEmpty { continue }
            lines.append(kind.title)
            for item in items {
                let owner = item.owner.map { label($0) + " — " } ?? ""
                let due = item.due.nonEmpty.map { " (" + $0 + ")" } ?? ""
                lines.append("• " + owner + render(item.body) + due)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}
