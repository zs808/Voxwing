import FinchEngine
import SwiftUI

struct LibraryOrganizerSheet: View {
    let app: Workspace
    @State private var writer: Writer

    init(app: Workspace) {
        self.app = app
        _writer = State(initialValue: app.preferences.writer == .extracts ? .apple : app.preferences.writer)
    }

    private var endpoint: Endpoint {
        var settings = app.preferences
        settings.writer = writer
        return settings.endpoint
    }

    var body: some View {
        let visible = app.visible
        let records = app.organizationCandidates(visible, writer: writer)
        let skipped = visible.count - records.count
        EditorSheet(title: String(localized: "Organize meetings with AI"), icon: "sparkles",
                    action: String(localized: "Organize now"), enabled: !records.isEmpty && !app.demo
                        && app.busy[app.organizationJob] == nil, width: 466, commit: {
            app.organizeLibrary(records, with: writer)
            app.sheet = nil
        }) {
            VStack(alignment: .leading, spacing: 10) {
                Label(String(localized: "Business project"), systemImage: "folder")
                    .fontWeight(.medium)
                Hint(String(localized: "Bring meetings on the same project together across dates."))
                Divider()
                Label(String(localized: "Meeting type"), systemImage: "square.grid.2x2")
                    .fontWeight(.medium)
                Hint(String(localized: "Switch between reviews, planning, updates and other meeting types."))
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(String(format: String(localized: "%@ meetings in this view to organize"), records.count.formatted()))
                        .fontWeight(.medium)
                    Spacer()
                    Picker(String(localized: "Provider"), selection: $writer) {
                        ForEach(Writer.allCases.filter { $0 != .extracts }) { service in
                            Label(service.title, systemImage: service.symbol).tag(service)
                        }
                    }.labelsHidden().fixedSize()
                }
                if !endpoint.displayModel.isEmpty {
                    Text(endpoint.displayModel).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                if writer.editableEndpoint && !endpoint.baseURL.isEmpty {
                    Text(endpoint.baseURL).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if skipped > 0 {
                    Hint(String(format: String(localized: "Skipping %@ meetings. Only ready meetings with a title or overview and no manual classification are eligible."), skipped.formatted()))
                }
                Hint(writer.isLocal
                     ? String(localized: "Uses only titles and summary overviews on this Mac. Original meetings and tags stay unchanged.")
                     : String(format: String(localized: "Sends titles and summary overviews to %@. Excludes private meetings, audio, transcripts and personal notes. Usage charges may apply."), writer.title))
            }
        }
    }
}

struct ClassificationSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var project: String
    @State private var kind: MeetingClassification.Kind

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        let item = app.organization.current.labels[note.id]
        _project = State(initialValue: item?.project ?? "")
        _kind = State(initialValue: item?.kind ?? .other)
    }

    var body: some View {
        EditorSheet(title: String(localized: "Edit meeting groups"), icon: "folder",
                    enabled: project.trimmed.count <= 48 && (project.nonEmpty != nil || kind != .other)
                        && app.busy[app.organizationJob] == nil, width: 430,
                    commit: { save(MeetingClassification(project: project.trimmed, kind: kind)) }) {
            Text(note.title).font(.headline).lineLimit(2)
            LabeledContent(String(localized: "Business project")) {
                TextField(String(localized: "Project name"), text: $project)
                    .textFieldStyle(.roundedBorder)
                if !app.organization.projects.isEmpty {
                    Menu(String(localized: "Choose a project"), systemImage: "chevron.down.circle") {
                        ForEach(app.organization.projects, id: \.self) { name in
                            Button(name) { project = name }
                        }
                    }.menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                }
            }
            Picker(String(localized: "Meeting type"), selection: $kind) {
                ForEach(MeetingClassification.Kind.allCases, id: \.self) { item in
                    Text(item.title).tag(item)
                }
            }
            Hint(String(localized: "AI keeps your manual groups. Clear them to include this meeting in the next run."))
            if app.organization.current.labels[note.id] != nil {
                Button(String(localized: "Clear classification")) { save(nil) }
                    .buttonStyle(.link).disabled(app.busy[app.organizationJob] != nil)
            }
        }
    }

    private func save(_ item: MeetingClassification?) {
        guard app.meeting(note.id) != nil, app.busy[app.organizationJob] == nil else { return }
        var next = app.organization
        next.assign(item, to: note.id)
        do {
            try app.saveOrganization(next)
            app.sheet = nil
        } catch { app.report(error) }
    }
}
