import FinchEngine
import Foundation

extension MeetingClassification.Kind {
    var title: String {
        switch self {
        case .requirements: String(localized: "Requirements review")
        case .technical: String(localized: "Technical design")
        case .sync: String(localized: "Project update")
        case .planning: String(localized: "Planning")
        case .troubleshooting: String(localized: "Troubleshooting")
        case .retrospective: String(localized: "Retrospective")
        case .customer: String(localized: "Customer meeting")
        case .interview: String(localized: "Interview")
        case .oneOnOne: String(localized: "One-on-one")
        case .workshop: String(localized: "Workshop")
        case .training: String(localized: "Training")
        case .other: String(localized: "Other")
        }
    }
}

struct LibraryOrganization: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case date, project, kind
        var title: String {
            switch self {
            case .date: String(localized: "Date")
            case .project: String(localized: "Project")
            case .kind: String(localized: "Type")
            }
        }
    }

    struct Group: Identifiable {
        let id: String
        let title: String
        var meetings: [Meeting]
    }

    struct Snapshot: Codable, Equatable {
        var mode: Mode = .date
        var labels: [UUID: MeetingClassification] = [:]
    }

    var current = Snapshot()
    var previous: Snapshot?
    var manual = Set<UUID>()

    var projects: [String] {
        var seen = Set<String>()
        return current.labels.values.compactMap { $0.project.nonEmpty }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .filter { seen.insert($0.lowercased()).inserted }
    }

    mutating func apply(_ labels: [UUID: MeetingClassification]) {
        var next = current
        for (id, value) in labels where !manual.contains(id) { next.labels[id] = value }
        if next.mode == .date { next.mode = .project }
        guard next != current else { return }
        previous = current
        current = next
    }

    mutating func assign(_ label: MeetingClassification?, to id: UUID) {
        current.labels[id] = label
        // A later correction survives undo of an earlier AI pass.
        previous?.labels[id] = label
        if label != nil { manual.insert(id) } else { manual.remove(id) }
        if current.labels.isEmpty { current.mode = .date }
        if previous?.labels.isEmpty == true { previous?.mode = .date }
    }

    mutating func undo() {
        guard let previous else { return }
        current = previous
        self.previous = nil
    }

    /// Newest meeting first within each section, newest section first.
    /// Pending meetings have a separate section at the end.
    func groups(_ notes: [Meeting]) -> [Group] {
        guard current.mode != .date else { return [] }
        var groups: [Group] = []
        var positions: [String: Int] = [:]
        var pending: [Meeting] = []
        for note in notes.sorted(by: { $0.startedAt > $1.startedAt }) {
            let label = current.labels[note.id]
            let key = current.mode == .project ? label?.project.nonEmpty : label?.kind.title
            guard let key else { pending.append(note); continue }
            let id = current.mode.rawValue + "/" + key.lowercased()
            if let i = positions[id] {
                groups[i].meetings.append(note)
            } else {
                positions[id] = groups.count
                groups.append(Group(id: id, title: key, meetings: [note]))
            }
        }
        if !pending.isEmpty {
            groups.append(Group(id: "pending", title: String(localized: "Unclassified"), meetings: pending))
        }
        return groups
    }
}

extension Workspace {
    func saveOrganization(_ next: LibraryOrganization) throws {
        guard !screenLocked, !organizationStorageError else { throw WorkflowError.unavailable }
        if !demo {
            guard let vault else { throw WorkflowError.unavailable }
            try vault.saveOrganization(next)
        }
        organization = next
    }

    func removeClassification(_ id: UUID) {
        guard organization.current.labels[id] != nil || organization.previous?.labels[id] != nil else { return }
        var next = organization
        next.assign(nil, to: id)
        do { try saveOrganization(next) }
        catch { organization = next; report(error) }
    }

    func setGrouping(_ mode: LibraryOrganization.Mode) {
        guard mode != organization.current.mode else { return }
        var next = organization
        next.current.mode = mode
        do { try saveOrganization(next) } catch { report(error) }
    }

    func undoOrganization() {
        guard jobs[organizationJob] == nil, organization.previous != nil else { return }
        var next = organization
        next.undo()
        do { try saveOrganization(next); notify(String(localized: "Previous meeting groups restored.")) }
        catch { report(error) }
    }

    func organizationCandidates(_ notes: [Meeting], writer: Writer) -> [Meeting] {
        notes.filter {
            $0.state == .ready && busy[$0.id] == nil && !organization.manual.contains($0.id)
                && (writer.isLocal || !$0.localOnly) && MeetingClassification.hasContent($0, local: writer.isLocal)
        }
    }

    func organizeLibrary(_ records: [Meeting], with writer: Writer) {
        guard !demo, !screenLocked, !organizationStorageError, !records.isEmpty,
              writer != .extracts, jobs[organizationJob] == nil else { return }
        var settings = preferences
        settings.writer = writer
        let endpoint = settings.endpoint
        run(organizationJob, String(localized: "Organizing meetings…")) { [self] in
            try Task.checkCancellation()
            guard let model = try settings.configuration() else { throw WorkflowError.unavailable }
            try await organize(records, writer: writer, endpoint: endpoint, engine: NotebookIntelligence(config: model))
        }
    }

    func organize(_ records: [Meeting], writer: Writer, endpoint: Endpoint,
                  engine: NotebookIntelligence) async throws {
        @MainActor func validate() throws {
            try Task.checkCancellation()
            var settings = preferences
            settings.writer = writer
            guard !screenLocked, !organizationStorageError, settings.endpoint == endpoint,
                  organizationCandidates(records, writer: writer).count == records.count else { throw WorkflowError.edited }
            let indices = Dictionary(uniqueKeysWithValues: meetings.indices.map { (meetings[$0].id, $0) })
            for note in records {
                guard let i = indices[note.id] else { throw WorkflowError.edited }
                let latest = meetings[i]
                guard latest.state == .ready, latest.archived == note.archived,
                      latest.localOnly == note.localOnly, latest.title == note.title, latest.recap.generatedBy == note.recap.generatedBy,
                      latest.titleIncludesNotes == note.titleIncludesNotes, latest.defaultTitle == note.defaultTitle,
                      latest.recap.overview == note.recap.overview, latest.recap.includesNotes == note.recap.includesNotes
                else { throw WorkflowError.edited }
            }
        }
        try validate()
        let labels = try await engine.organizeLibrary(records, progress: progress(organizationJob), willSend: validate)
        try validate()
        var next = organization
        next.apply(labels)
        try saveOrganization(next)
        notify(String(format: String(localized: "Organized %@ meetings by project and type."), labels.count.formatted()))
    }
}
