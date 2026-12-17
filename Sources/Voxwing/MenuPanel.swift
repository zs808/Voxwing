import AppKit
import FinchEngine
import SwiftUI

struct MenuPanel: View {
    @Bindable var app: Workspace
    @Environment(\.openWindow) private var open
    @State private var search = ""
    @State private var hovered: UUID?
    private var recent: [Meeting] {
        let term = search.trimmed
        let folded = app.foldedRecordings
        if term.isEmpty { return Array(app.meetings.filter { !$0.archived && !folded.contains($0.id) }.prefix(4)) }
        let matches = Set(app.searchIndex(term) ?? [])
        return Array(app.meetings.filter { matches.contains($0.id) || $0.title.localizedStandardContains(term) }.prefix(5))
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                BrandMark(size: 34)
                Text("Voxwing").font(.title3.bold())
                Spacer()
                SmallAction(title: String(localized: "Settings"), symbol: "gearshape") { show { app.sheet = .settings(.general) } }
                SmallAction(title: String(localized: "Open library"), symbol: "macwindow") { show {} }
            }
            if let live = app.session {
                LivePill(owner: app, live: live).disabled(!live.canControl)
            } else {
                HStack {
                    Button {
                        show { app.setupRecording() }
                    } label: {
                        Label(String(localized: "Record"), systemImage: "record.circle").frame(maxWidth: .infinity)
                    }.buttonStyle(.glassProminent)
                    Button {
                        show { app.importPanel() }
                    } label: {
                        Label(String(localized: "Import"), systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                    }.buttonStyle(.glass)
                }.controlSize(.large)
            }
            if let event = app.events.first, app.session == nil {
                Button {
                    show { app.setupRecording(event: event) }
                } label: {
                    HStack {
                        Image(systemName: "calendar").foregroundStyle(.tint)
                        Text(event.title).lineLimit(1)
                        Spacer()
                        Text(event.start, style: .time).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }.buttonStyle(.plain)
            }
            Divider()
            if !app.meetings.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(String(localized: "Find a meeting"), text: $search).textFieldStyle(.plain)
                        .onSubmit { if let first = recent.first { show { app.show(first.id) } } }
                    if !search.isEmpty {
                        Button(String(localized: "Clear"), systemImage: "xmark.circle.fill") { search = "" }
                            .buttonStyle(.plain).labelStyle(.iconOnly)
                    }
                }
                VStack(spacing: 1) {
                    ForEach(recent) { note in
                        Button {
                            show { app.show(note.id) }
                        } label: {
                            MeetingRow(note: note, busy: app.busy[note.id] != nil)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(hovered == note.id ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 10))
                        }.buttonStyle(.plain).onHover { hovered = $0 ? note.id : nil }
                    }
                    if recent.isEmpty { Text(String(localized: "No matching meetings")).foregroundStyle(.secondary).padding(10) }
                }.padding(.horizontal, -7)
            } else {
                Button(String(localized: "Explore an example")) { show { app.addExample() } }.buttonStyle(.link)
            }
            Divider()
            HStack(spacing: 7) {
                Circle().fill(app.preferences.finishedSetup && app.preferences.detectMeetings ? .green : .secondary)
                    .frame(width: 7, height: 7)
                Text(app.preferences.finishedSetup && app.preferences.detectMeetings ? String(localized: "Call detection on") : String(localized: "Manual recording"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "Quit")) { NSApplication.shared.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(width: 330)
        .onAppear { app.bootstrap(); search = "" }
    }

    private func show(_ action: () -> Void) {
        let panel = NSApp.keyWindow
        if panel?.isKind(of: NSPanel.self) == true, panel?.sheetParent == nil { panel?.orderOut(nil) }
        open(id: "library")
        NSApp.activate(ignoringOtherApps: true)
        action()
    }
}
