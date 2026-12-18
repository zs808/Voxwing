import FinchEngine
import SwiftUI

struct RecapTemplatePicker: View {
    let label: String
    let library: RecapTemplates
    @Binding var selection: RecapTemplates.ID

    var body: some View {
        Picker(label, selection: $selection) {
            if !library.personal.isEmpty {
                ForEach(library.personal, id: \.self) { id in Text(library.name(id)).tag(id) }
                Divider()
            }
            ForEach(RecapTemplates.builtIns, id: \.self) { id in Text(library.name(id)).tag(id) }
        }
    }
}

struct RecapTemplateManager: View {
    let app: Workspace
    @State private var draft: RecapTemplates
    @State private var selected: RecapTemplates.ID
    @State private var deleting = false
    @State private var saveFailed = false
    @FocusState private var naming: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    init(app: Workspace) {
        self.app = app
        let library = app.preferences.recapTemplates
        _draft = State(initialValue: library)
        _selected = State(initialValue: library.preferred)
    }

    private var personal: Bool { if case .personal = selected { true } else { false } }
    private var invalid: RecapTemplates.ID? {
        (draft.personal + RecapTemplates.builtIns).first { draft.issue($0) != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(String(localized: "Summary templates"), systemImage: "doc.text")
                    .font(.title2.bold())
                Spacer()
                Button { create(copy: false) } label: {
                    Label(String(localized: "New template"), systemImage: "plus")
                }.buttonStyle(.bordered)
            }.padding(.horizontal, 20).frame(height: 62)
            Divider()
            HStack(spacing: 0) {
                sidebar.frame(width: 202)
                Divider()
                editor.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(20).background(.background.secondary)
            }
            Divider()
            HStack(spacing: 12) {
                if let invalid {
                    Button(draft.issue(invalid) ?? "") { selected = invalid }
                        .buttonStyle(.link).foregroundStyle(.orange)
                }
                Spacer()
                Button { dismiss() } label: {
                    Text(String(localized: "Cancel")).foregroundStyle(scheme == .dark ? Color.white : .primary)
                }.keyboardShortcut(.cancelAction).buttonStyle(.glass)
                Button {
                    do {
                        try app.saveTemplates(draft)
                        dismiss()
                    } catch { saveFailed = true }
                } label: {
                    if scheme == .dark {
                        Text(String(localized: "Save")).foregroundStyle(.white)
                    } else {
                        Text(String(localized: "Save"))
                    }
                }.keyboardShortcut(.defaultAction).buttonStyle(.glassProminent).disabled(invalid != nil)
            }.controlSize(.large).padding(.horizontal, 20).frame(height: 64)
        }
        .frame(width: 736, height: 538)
        .alert(String(localized: "Settings couldn’t be saved to your encrypted library. Check disk space and permissions before quitting."),
               isPresented: $saveFailed) {}
        .confirmationDialog(String(format: String(localized: "Delete “%@”?"), draft.name(selected)),
                            isPresented: $deleting, titleVisibility: .visible) {
            Button(String(localized: "Delete"), role: .destructive) {
                draft.remove(selected)
                selected = draft.preferred
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Existing summaries stay unchanged. Deleting the default restores freeform summaries."))
        }
    }

    private var sidebar: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if !draft.personal.isEmpty {
                        section(String(localized: "My templates"), draft.personal)
                    }
                    section(String(localized: "Built-in templates"), RecapTemplates.builtIns)
                }.padding(.horizontal, 10).padding(.vertical, 8)
            }
            .onChange(of: selected, initial: true) { _, id in proxy.scrollTo(id) }
        }
    }

    @ViewBuilder private func section(_ title: String, _ ids: [RecapTemplates.ID]) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 6)
        ForEach(ids, id: \.self) { id in
            Button { selected = id } label: {
                HStack(spacing: 8) {
                    Text(draft.name(id).nonEmpty ?? String(localized: "New template")).lineLimit(1)
                    Spacer(minLength: 0)
                    if draft.issue(id) != nil {
                        Image(systemName: "exclamationmark.circle").accessibilityLabel(String(localized: "Needs attention"))
                    } else if id == draft.preferred {
                        Image(systemName: "star.fill").font(.caption).accessibilityLabel(String(localized: "Default template"))
                    } else if draft.isModified(id) {
                        Image(systemName: "pencil").font(.caption).accessibilityLabel(String(localized: "Modified"))
                    }
                }.padding(.horizontal, 10).frame(height: 29)
                    .foregroundStyle(selected == id ? Color.white : Color.primary)
                    .background(selected == id ? Color.accentColor : Color.clear, in: .rect(cornerRadius: 7))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).id(id).help(draft.name(id))
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if personal {
                    TextField(String(localized: "Template name"), text: Binding(
                        get: { draft.name(selected) }, set: { draft.rename(selected, to: $0) }
                    )).textFieldStyle(.roundedBorder).focused($naming).controlSize(.large)
                } else {
                    Text(draft.name(selected)).font(.title3.bold()).lineLimit(1)
                }
                Spacer(minLength: 5)
                if draft.preferred == selected {
                    Label(String(localized: "Default template"), systemImage: "star.fill")
                        .font(.callout).foregroundStyle(Color.accentColor)
                } else {
                    Button(String(localized: "Set as default")) { draft.preferred = selected }
                }
            }.frame(height: 32)
            HStack {
                Text(String(localized: "Summary prompt")).font(.headline)
                Spacer()
                Text("\(draft.prompt(selected).count) / 1200").monospacedDigit().font(.caption)
                    .foregroundStyle(draft.prompt(selected).count > 1200 ? Color.orange : .secondary)
            }
            TextEditor(text: Binding(
                get: { draft.prompt(selected) }, set: { draft.edit(selected, text: $0) }
            )).font(.body).lineSpacing(4).scrollContentBackground(.hidden).padding(8)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                .accessibilityLabel(String(localized: "Summary prompt")).id(selected)
            HStack {
                Button { create(copy: true) } label: {
                    Label(String(localized: "Duplicate"), systemImage: "doc.on.doc")
                }
                Spacer()
                if personal {
                    Button(String(localized: "Delete"), role: .destructive) { deleting = true }
                } else {
                    Button(String(localized: "Restore original")) { draft.restore(selected) }
                        .disabled(!draft.isModified(selected))
                }
            }
            if draft.prompt(selected).count > 1200 {
                Hint(String(localized: "Only the first 1,200 characters are sent."))
            } else {
                Hint(String(localized: "Only the selected prompt is used. All styles check for decisions, actions, open questions, highlights and risks, with speaker links and citations when supported."))
            }
        }
    }

    private func create(copy: Bool) {
        let id = draft.add(copying: copy ? selected : nil)
        selected = id
        naming = true
    }
}
