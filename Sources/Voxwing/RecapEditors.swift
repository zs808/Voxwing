import FinchEngine
import SwiftUI

struct OverviewSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var text: String
    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        _text = State(initialValue: note.recap.overview)
    }
    var body: some View {
        EditorSheet(title: String(localized: "Edit overview"), icon: "pencil", width: 510, commit: save) {
            EditorBox(text: $text, hint: String(localized: "What mattered most?"), height: 190)
            MentionControl(note: note, text: $text)
        }
    }

    private func save() {
        app.change(note.id) { note in
            var value = note.recap
            value.overview = text.trimmed
            value.generatedBy = String(localized: "Edited")
            value.automaticTemplate = nil
            note.replaceRecap(value)
        }
        app.sheet = nil
    }
}

struct ItemSheet: View {
    let app: Workspace
    let note: Meeting
    let isNew: Bool
    @State private var item: RecapItem
    @State private var remove = false
    @State private var sourcePicker = false
    @State private var filter = ""

    init(app: Workspace, note: Meeting, itemID: UUID?) {
        self.app = app
        self.note = note
        self.isNew = itemID == nil
        _item = State(initialValue: note.recap.items.first { $0.id == itemID } ?? RecapItem(kind: .action, body: ""))
    }

    var body: some View {
        EditorSheet(title: isNew ? String(localized: "Add an item") : String(localized: "Edit item"), icon: item.kind.icon, enabled: !item.body.trimmed.isEmpty, commit: save) {
            Picker(String(localized: "Section"), selection: $item.kind) {
                ForEach(ItemKind.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }
            EditorBox(text: $item.body, hint: String(localized: "Write a decision, action or question"), height: 90)
            MentionControl(note: note, text: $item.body)
            if !note.speakers.isEmpty {
                Picker(String(localized: "Owner"), selection: $item.owner) {
                    Text(String(localized: "No owner")).tag(String?.none)
                    ForEach(note.visibleSpeakers(excluding: note.shortTurnIDs).filter { $0.id != item.owner }) {
                        Text($0.label).tag(Optional($0.id))
                    }
                    if let owner = item.owner, let person = note.speaker(owner) {
                        Text(person.label).tag(Optional(owner))
                    }
                }
            }
            if item.kind == .action {
                HStack {
                    TextField(String(localized: "Due (optional)"), text: $item.due).textFieldStyle(.roundedBorder)
                    Toggle(String(localized: "Completed"), isOn: $item.done)
                }
            }
            HStack {
                if !note.utterances.isEmpty {
                    Button(note.citation(item).map { String(localized: "Source · ") + note.transcriptTime($0.start) } ?? String(localized: "Link transcript…"),
                           systemImage: "link") { sourcePicker = true }
                        .popover(isPresented: $sourcePicker) { sources }
                }
                Spacer()
                if !isNew {
                    Button(String(localized: "Delete item…"), role: .destructive) { remove = true }
                }
            }
        }
        .confirmationDialog(String(localized: "Delete this summary item?"), isPresented: $remove, titleVisibility: .visible) {
            Button(String(localized: "Delete"), role: .destructive) {
                app.change(note.id) { note in
                    var next = note.recap
                    next.items.removeAll { $0.id == item.id }
                    note.replaceRecap(next)
                }
                app.sheet = nil
            }
        }
    }

    private var sources: some View {
        let shorts = note.shortTurnIDs
        return VStack {
            TextField(String(localized: "Find a line"), text: $filter).textFieldStyle(.roundedBorder)
            SheetList(vertical: 5) {
                Button(String(localized: "No source")) { item.citation = nil; sourcePicker = false }.buttonStyle(.link)
                ForEach(note.utterances.filter { filter.isEmpty || $0.text.localizedStandardContains(filter) }) { line in
                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            item.citation = line.id
                            sourcePicker = false
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(note.transcriptTime(line.start) + " · " + note.turnLabel(line, shorts: shorts)).font(.caption).foregroundStyle(.secondary)
                                Text(line.text).lineLimit(3).multilineTextAlignment(.leading)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider()
                    }
                }
            }.id(filter)
        }.padding(16).frame(width: 350, height: 310)
    }

    private func save() {
        item.body = item.body.trimmed
        if item.kind != .action { item.due = ""; item.done = false }
        app.change(note.id) { note in
            var value = note.recap
            if let i = value.items.firstIndex(where: { $0.id == item.id }) { value.items[i] = item }
            else { value.items.append(item) }
            value.generatedBy = String(localized: "Edited")
            value.automaticTemplate = nil
            note.replaceRecap(value)
        }
        app.sheet = nil
    }
}

private struct MentionControl: View {
    let note: Meeting
    @Binding var text: String
    var body: some View {
        let people = note.visibleSpeakers(excluding: note.shortTurnIDs)
        if !people.isEmpty {
            HStack {
                Menu(String(localized: "Mention a speaker")) {
                    ForEach(people) { who in
                        Button(who.label) {
                            if !text.isEmpty && text.last?.isWhitespace == false { text += " " }
                            text += who.token
                        }
                    }
                }.fixedSize()
                Text(String(localized: "Codes such as [[p1]] follow name changes.")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
