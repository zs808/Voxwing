import AppKit
import FinchEngine
import SwiftUI

struct AgendaView: View {
    let app: Workspace

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text(String(localized: "Upcoming")).font(.largeTitle.bold())
                    Spacer()
                    if app.preferences.calendar {
                        Button(String(localized: "Refresh"), systemImage: "arrow.clockwise", action: app.refreshEvents).buttonStyle(.glass)
                    }
                }
                if !app.preferences.calendar || !app.calendar.authorized {
                    ContentUnavailableView {
                        Label(String(localized: "Connect Calendar"), systemImage: "calendar.badge.plus")
                    } description: {
                        Text(String(localized: "See meetings in the next 24 hours, join calls and use attendee names as suggestions. macOS asks for full access. Voxwing only reads events."))
                            .frame(maxWidth: 360)
                    } actions: {
                        Button(String(localized: "Connect Calendar…"), action: app.enableCalendar).buttonStyle(.glassProminent).disabled(app.demo)
                    }.padding(.top, 76)
                } else if app.events.isEmpty {
                    ContentUnavailableView(String(localized: "Nothing scheduled"), systemImage: "calendar", description: Text(String(localized: "No meetings in the next 24 hours.")))
                        .padding(.top, 76)
                } else {
                    Text(String(localized: "Next 24 hours")).foregroundStyle(.secondary)
                    ForEach(app.events) { EventRow(app: app, event: $0) }
                }
            }.frame(maxWidth: 820, alignment: .leading).padding(32).frame(maxWidth: .infinity)
        }.onAppear { app.refreshEvents() }
    }
}

struct EventRow: View {
    let app: Workspace
    let event: CalendarMeeting
    private var related: Meeting? {
        app.meetings.first { $0.calendarTitle == event.title || $0.title.caseInsensitiveCompare(event.title) == .orderedSame }
    }

    var body: some View {
        SectionSurface {
            HStack(alignment: .center, spacing: 14) {
                VStack(spacing: 0) {
                    Text(event.start.formatted(.dateTime.month(.abbreviated))).font(.caption.bold()).foregroundStyle(.red)
                    Text(event.start.formatted(.dateTime.day())).font(.title.weight(.medium)).monospacedDigit()
                }.frame(width: 46, height: 46).background(.background, in: .rect(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.title).font(.headline).lineLimit(2)
                    Text(event.start.formatted(date: .omitted, time: .shortened) + " – " + event.end.formatted(date: .omitted, time: .shortened)
                         + (event.calendarName.isEmpty ? "" : " · " + event.calendarName))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let url = event.joinURL {
                    Button(String(localized: "Join"), systemImage: "video") { NSWorkspace.shared.open(url) }.buttonStyle(.glass)
                }
                Button(String(localized: "Record…")) { app.setupRecording(event: event) }.buttonStyle(.glassProminent)
                    .disabled(app.session != nil)
            }
            if !event.names.isEmpty {
                Label(event.names.joined(separator: ", "), systemImage: "person.2")
                    .foregroundStyle(.secondary).font(.callout).lineLimit(2)
            }
            if let prior = related {
                Divider()
                Button { app.show(prior.id) } label: {
                    Label(String(format: String(localized: "Last meeting on %@ · %@ open tasks"), "\(prior.startedAt.formatted(date: .abbreviated, time: .omitted))", "\(prior.openActions.count)"),
                          systemImage: "clock.arrow.circlepath")
                }.buttonStyle(.link)
                if let line = prior.recap.overview.nonEmpty { Text(prior.render(line)).lineLimit(3) }
            }
        }
    }
}

/// Resolve at display time so changing "me" never rewrites a recording, an
/// owner, or the microphone flag used by the audio processing pipeline.
struct PersonalVoice: Equatable {
    let id: UUID
    let displayName: String
    fileprivate let uniqueNames: Set<String>

    init?(id: UUID?, directory: [KnownVoice]) {
        guard let id, let person = directory.first(where: { $0.id == id }) else { return nil }
        self.id = id
        displayName = person.displayName
        var names = Set([person.name, person.displayName].compactMap(\.nonEmpty))
        for other in directory where other.id != id {
            names.remove(other.name.trimmed)
            names.remove(other.displayName.trimmed)
        }
        uniqueNames = names
    }
}

extension Speaker {
    func belongsToMe(_ profile: PersonalVoice?) -> Bool {
        guard isIndividual else { return false }
        guard let profile else { return isMe }
        if let confirmedVoiceID { return confirmedVoiceID == profile.id }
        if let name = name.nonEmpty { return profile.uniqueNames.contains(name) }
        if isMe { return true }
        guard voiceSuggestion == true else { return false }
        if let suggestedVoiceID { return suggestedVoiceID == profile.id }
        // Older voice matches predate contact IDs. Never count ordinary AI name guesses.
        guard let hint = suggestedName?.nonEmpty else { return false }
        return profile.uniqueNames.contains(hint)
    }
}

struct FollowUpGroup: Identifiable {
    let note: Meeting
    let items: [RecapItem]
    var id: UUID { note.id }

    static func matching(_ meetings: [Meeting], completed: Bool = false, mine: Bool = false,
                         filter: String = "", profile: PersonalVoice? = nil) -> [Self] {
        let query = filter.trimmed
        return meetings.compactMap { note in
            guard !note.archived else { return nil }
            let matchesTitle = query.isEmpty || note.title.localizedStandardContains(query)
            let items = note.recap.items.filter { item in
                guard item.kind == .action, item.done == completed else { return false }
                if !mine && matchesTitle { return true }
                let owner = item.owner.flatMap(note.speaker)
                let assignedToMe = owner?.belongsToMe(profile) == true
                if mine && !assignedToMe { return false }
                return matchesTitle || item.due.localizedStandardContains(query)
                    || item.owner.map { note.label($0).localizedStandardContains(query) } == true
                    || (assignedToMe && profile?.displayName.localizedStandardContains(query) == true)
                    || note.render(item.body).localizedStandardContains(query)
            }
            return items.isEmpty ? nil : Self(note: note, items: items)
        }
    }
}

struct FollowUps: View {
    let app: Workspace
    @State private var completed = false
    @State private var mine = false
    @State private var filter = ""

    var body: some View {
        let folded = app.foldedRecordings
        let profile = app.personalVoice
        let groups = FollowUpGroup.matching(app.meetings.filter { !folded.contains($0.id) }, completed: completed,
                                            mine: mine, filter: filter, profile: profile)
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(String(localized: "Next steps")).font(.largeTitle.bold())
                Spacer()
                Picker(String(localized: "Status"), selection: $completed) {
                    Text(String(localized: "Open")).tag(false)
                    Text(String(localized: "Done")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 160)
            }
            HStack(spacing: 16) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(String(localized: "Filter by person, meeting or task"), text: $filter).textFieldStyle(.plain)
                Toggle(isOn: $mine) {
                    HStack(spacing: 5) {
                        Text(String(localized: "Assigned to me")).fixedSize()
                        if let profile {
                            Text(profile.displayName).lineLimit(1).foregroundStyle(.secondary)
                                .frame(maxWidth: 135, alignment: .leading)
                        }
                    }
                }.toggleStyle(.checkbox)
                    .help(profile?.displayName ?? String(localized: "Only the call microphone is recognized. Choose Set as me in Settings → Voice recognition → Voice library."))
            }
            Divider()
            RecapList {
                Group {
                    ForEach(groups) { group in
                        let note = group.note
                        let citations = note.citedLines(for: group.items)
                        Button { app.show(note.id) } label: {
                            HStack {
                                SourceBadge(note: note, size: 25)
                                Text(note.title).font(.headline)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary).imageScale(.small)
                                Spacer()
                                Text(note.startedAt, style: .date).font(.callout).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.top, group.id == groups.first?.id ? 0 : 15)
                        ForEach(group.items) { item in
                            RecapRow(app: app, note: note, item: item, citation: item.citation.flatMap { citations[$0] })
                        }
                    }
                    if groups.isEmpty {
                        ContentUnavailableView(completed ? String(localized: "No completed tasks") : String(localized: "No open tasks"),
                                               systemImage: "checkmark.circle",
                                               description: Text(String(localized: "Tasks from unarchived meeting summaries appear here.")))
                            .padding(.top, 60)
                    }
                }
            }.contentMargins(.bottom, 40, for: .scrollContent)
        }
        .padding(.horizontal, 32).padding(.top, 26).frame(maxWidth: 880)
    }
}
