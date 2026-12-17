import FinchEngine
import SwiftUI

struct MentionText: View {
    let app: Workspace
    let note: Meeting
    let text: String
    private var attributed: AttributedString {
        var result = AttributedString()
        var start = text.startIndex
        for match in text.matches(of: /\[\[(p[0-9]+)\]\]/) {
            result += AttributedString(String(text[start..<match.range.lowerBound]))
            let id = String(match.output.1)
            if let speaker = note.speaker(id) {
                var tag = AttributedString(speaker.label)
                let color = Wing.color(speaker)
                tag.foregroundColor = color
                tag.backgroundColor = color.opacity(0.13)
                tag.inlinePresentationIntent = .stronglyEmphasized
                tag.link = URL(string: "voxwing-speaker://" + id)
                result += tag
            } else { result += AttributedString(String(localized: "Unknown")) }
            start = match.range.upperBound
        }
        result += AttributedString(String(text[start...]))
        return result
    }

    var body: some View {
        Group {
            if text.contains("[[") {
                Text(attributed)
                    .accessibilityRepresentation {
                        VStack {
                            Text(note.render(text))
                            ForEach(note.speakers.filter { text.contains($0.token) }) { speaker in
                                Button(String(format: String(localized: "Name or merge %@"), "\(speaker.label)")) { app.sheet = .speaker(note.id, speaker.id) }
                                    .disabled(note.state == .recording || app.busy[note.id] != nil)
                            }
                        }.accessibilityElement(children: .contain)
                    }
            }
            else { Text(text).textSelection(.enabled) }
        }
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "voxwing-speaker", let id = url.host, note.speaker(id) != nil,
                      app.busy[note.id] == nil, note.state != .recording else { return .discarded }
                app.sheet = .speaker(note.id, id)
                return .handled
            })
    }
}

// The variable-height section headers and rows in a LazyVStack could keep
// re-estimating each other's positions on macOS. Let List reuse native rows.
struct RecapList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List {
            content
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 5, leading: 2, bottom: 5, trailing: 2))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }
}

extension Meeting {
    // Keep only the lines used by these rows, with the same first-match
    // semantics as citation(_:). Don't rescan the transcript on every hover.
    func citedLines(for items: [RecapItem]) -> [UUID: Utterance] {
        var remaining = Set(items.compactMap(\.citation))
        guard !remaining.isEmpty else { return [:] }
        var result: [UUID: Utterance] = [:]
        for line in utterances where remaining.remove(line.id) != nil {
            result[line.id] = line
            if remaining.isEmpty { break }
        }
        return result
    }
}

struct RecapRow: View {
    let app: Workspace
    let note: Meeting
    let item: RecapItem
    let citation: Utterance?
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            if item.kind == .action {
                Button(item.done ? String(localized: "Reopen task") : String(localized: "Complete task"),
                       systemImage: item.done ? "checkmark.circle.fill" : "circle") {
                    app.change(note.id) { note in
                        guard let i = note.recap.items.firstIndex(where: { $0.id == item.id }) else { return }
                        note.recap.items[i].done.toggle()
                    }
                }
                .buttonStyle(.plain).labelStyle(.iconOnly).font(.system(size: 16))
                .foregroundStyle(item.done ? Color.teal : .secondary)
            } else {
                Text("•").font(.system(size: 16, weight: .bold)).foregroundStyle(item.kind.tint)
                    .frame(width: 16).accessibilityHidden(true)
            }
            if let owner = item.owner { SpeakerButton(note: note, id: owner, app: app, compact: true) }
            MentionText(app: app, note: note, text: item.body)
                .font(.system(size: 14)).lineSpacing(3).strikethrough(item.done).opacity(item.done ? 0.6 : 1)
            Spacer(minLength: 0)
            if let due = item.due.nonEmpty {
                Text(due).lineLimit(1).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: .capsule)
                    .help(due)
            }
            if let citation {
                Button(note.transcriptTime(citation.start)) { app.goToLine(citation, in: note) }
                    .buttonStyle(.plain).font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary).fixedSize()
                    .help(String(citation.text.prefix(220)))
            }
            Button(String(localized: "Edit item"), systemImage: "pencil") { app.sheet = .editItem(note.id, item.id) }
                .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(hovered ? .secondary : .quaternary)
                .help(String(localized: "Edit item"))
        }.frame(minHeight: 23).padding(.leading, 2).contentShape(Rectangle())
        .disabled(app.busy[note.id] != nil || note.state == .recording)
        .onHover { hovered = $0 }
        .contextMenu {
            Button(String(localized: "Edit…")) { app.sheet = .editItem(note.id, item.id) }
            Button(String(localized: "Copy")) { app.copy(note.render(item.body)) }
            if let citation {
                Button(String(localized: "Show in transcript")) { app.goToLine(citation, in: note) }
            }
        }
    }
}

struct Notepad: View {
    let app: Workspace
    let note: Meeting
    let live: LiveSession?
    @State private var marker = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Heading(text: String(localized: "My notes"), icon: "note.text", color: .orange)
                Spacer()
                Text(String(localized: "Saved on this Mac")).font(.caption).foregroundStyle(.secondary)
                SmallAction(title: String(localized: "Copy notes"), symbol: "doc.on.doc") { app.copy(note.notes) }.disabled(note.notes.isEmpty)
            }
            ZStack(alignment: .topLeading) {
                if note.notes.isEmpty {
                    Text(String(localized: "Add context, ideas or questions…")).foregroundStyle(.tertiary).padding(.leading, 5)
                }
                TextEditor(text: Binding(get: { note.notes }, set: { value in
                    app.change(note.id, delayed: true) { $0.notes = value }
                })).scrollContentBackground(.hidden).font(.system(size: 15)).lineSpacing(4)
                    .accessibilityLabel(String(localized: "Meeting notes"))
            }.frame(minHeight: 72)
            if live != nil || !note.tracks.isEmpty {
                HStack {
                    TextField(String(localized: "Bookmark this moment"), text: $marker).textFieldStyle(.roundedBorder)
                        .onSubmit { bookmark() }
                    Button(String(localized: "Add bookmark"), systemImage: "bookmark", action: bookmark).buttonStyle(.glass)
                }
            }
            if !note.bookmarks.isEmpty {
                ScrollView { BookmarksView(app: app, note: note) }.frame(maxHeight: 140)
            }
        }.padding(.vertical, 16)
    }

    private func bookmark() {
        app.addBookmark(note.id, at: live?.elapsed ?? app.player.time, text: marker)
        marker = ""
    }
}

struct BookmarksView: View {
    let app: Workspace
    let note: Meeting
    @FocusState private var editing: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Heading(text: String(localized: "Bookmarks"), icon: "bookmark", color: .orange)
            ForEach(note.bookmarks.sorted { $0.time < $1.time }) { marker in
                HStack(spacing: 10) {
                    Button(note.transcriptTime(marker.time)) {
                        if !note.tracks.isEmpty { app.play(note, from: marker.time) }
                        if let line = note.utterances.min(by: { abs($0.start - marker.time) < abs($1.start - marker.time) }) {
                            app.show(note.id, tab: .transcript)
                            app.findText = ""
                            app.revealLine = line.id
                        }
                    }.buttonStyle(.link).font(.body.monospacedDigit())
                    TextField(String(localized: "Bookmark"), text: Binding(get: { marker.text }, set: { value in
                        app.change(note.id, delayed: true) { meeting in
                            if let i = meeting.bookmarks.firstIndex(where: { $0.id == marker.id }) { meeting.bookmarks[i].text = value }
                        }
                    })).textFieldStyle(.plain).focused($editing, equals: marker.id)
                    SmallAction(title: String(localized: "Remove bookmark"), symbol: "xmark.circle") {
                        app.change(note.id) { $0.bookmarks.removeAll { $0.id == marker.id } }
                    }
                }
            }
        }
        .onChange(of: app.tab) { _, _ in editing = nil }
        .onChange(of: note.id) { _, _ in editing = nil }
    }
}
