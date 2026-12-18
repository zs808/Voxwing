import FinchEngine
import SwiftUI

struct MeetingParticipants: Equatable {
    var selected: Set<UUID> = []
    var additional = ""

    static func from(_ note: Meeting, contacts: [KnownVoice]) -> Self {
        let ids = (note.voiceContactIDs ?? []).intersection(contacts.map(\.id))
        let selectedNames = Set(contacts.filter { ids.contains($0.id) }.map(\.name))
        return Self(selected: ids, additional: note.invitees.filter { !selectedNames.contains($0) }.joined(separator: ", "))
    }

    var names: [String] {
        additional.split(whereSeparator: { ",，、;；\n".contains($0) }).compactMap { String($0).nonEmpty }
    }

    func candidates(_ contacts: [KnownVoice]) -> [KnownVoice] {
        guard !selected.isEmpty || !names.isEmpty else { return contacts }
        let typed = Set(names)
        return contacts.filter { selected.contains($0.id) || typed.contains($0.name) }
    }

    func apply(to note: inout Meeting, contacts: [KnownVoice]) {
        let restricted = !selected.isEmpty || !names.isEmpty
        let people = restricted ? candidates(contacts) : []
        let scope = restricted ? Set(people.map(\.id)) : nil
        var seen: Set<String> = []
        let invitees = (people.map(\.name) + names).filter { seen.insert($0).inserted }
        if scope != note.voiceContactIDs || invitees != note.invitees {
            note.voiceChecks = nil
            for i in note.speakers.indices where note.speakers[i].needsName {
                note.speakers[i].suggestedName = nil
                note.speakers[i].suggestionReason = nil
                note.speakers[i].voiceSuggestion = nil
            }
        }
        note.voiceContactIDs = scope
        note.invitees = invitees
        note.suggestParticipants()
    }
}

struct ParticipantPicker: View {
    let contacts: [KnownVoice]
    @Binding var participants: MeetingParticipants
    @State private var open = false
    @State private var query = ""

    var body: some View {
        let labels = contacts.filter { participants.selected.contains($0.id) }.map(\.displayName) + participants.names
        HStack {
            Label(String(localized: "Participants"), systemImage: "person.2")
            Spacer()
            Button { open.toggle() } label: {
                HStack {
                    Text(labels.isEmpty ? String(localized: "Optional") : labels.joined(separator: ", "))
                        .lineLimit(1).truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }.frame(maxWidth: 300, alignment: .trailing)
                .popover(isPresented: $open, arrowEdge: .bottom) { choices }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Participants")).font(.headline)
                Spacer()
                Button(String(localized: "Clear")) { participants = .init() }.buttonStyle(.link)
            }
            if !contacts.isEmpty {
                if contacts.count > 8 {
                    TextField(String(localized: "Search by name or department"), text: $query)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(contacts.filter { query.trimmed.isEmpty || $0.displayName.localizedStandardContains(query.trimmed) }) { person in
                            Toggle(isOn: Binding(get: { participants.selected.contains(person.id) }, set: { enabled in
                                if enabled { participants.selected.insert(person.id) }
                                else { participants.selected.remove(person.id) }
                            })) {
                                HStack {
                                    Text(person.displayName).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "waveform").foregroundStyle(.secondary)
                                }
                            }.toggleStyle(.checkbox)
                        }
                    }
                }.frame(height: min(CGFloat(contacts.count) * 27, 196))
            }
            TextField(String(localized: "Other names, separated by commas"), text: $participants.additional)
                .textFieldStyle(.roundedBorder)
            Hint(String(localized: "Match selected voices locally. Other names help with name suggestions. Uncertain speakers stay unnamed."))
            HStack { Spacer(); Button(String(localized: "Done")) { open = false }.buttonStyle(.glassProminent) }
        }.padding(16).frame(width: 338)
    }
}
