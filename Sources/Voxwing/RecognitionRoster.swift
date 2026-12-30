import FinchEngine
import SwiftUI

struct RecognitionRoster: View {
    let app: Workspace
    let note: Meeting
    let local: [String]
    @State private var selected: Set<UUID>
    @State private var selectedLocal: Set<String>
    @State private var query = ""
    @State private var additional = ""

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        let refs = note.sampleReferences(directory: app.knownVoices, personal: app.preferences.personalVoiceID)
        local = Set(refs.values.filter { $0.contact == nil }.map(\.name)).sorted()
        _selected = State(initialValue: Set(app.knownVoices.map(\.id)))
        _selectedLocal = State(initialValue: Set(local))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(String(localized: "Who attended?"), systemImage: "person.2")
                .font(.title2.bold())
            Text(String(localized: "Compare every turn locally using only the selected voice samples. Previous speakers and groups will be replaced."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(String(format: String(localized: "%lld references selected"), selected.count + selectedLocal.count))
                    .font(.headline)
                Spacer()
                Button(String(localized: "Select all")) {
                    selected = Set(app.knownVoices.map(\.id))
                    selectedLocal = Set(local)
                }
                Button(String(localized: "Clear")) { selected = []; selectedLocal = [] }
            }.buttonStyle(.link)
            TextField(String(localized: "Search by name or department"), text: $query)
                .textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(app.knownVoices.filter { query.trimmed.isEmpty || $0.displayName.localizedStandardContains(query.trimmed) }) { person in
                        Toggle(person.displayName, isOn: $selected[includes: person.id])
                    }
                    ForEach(local.filter { query.trimmed.isEmpty || $0.localizedStandardContains(query.trimmed) }, id: \.self) { value in
                        Toggle(isOn: $selectedLocal[includes: value]) {
                            HStack {
                                Text(value)
                                Text(String(localized: "Meeting only")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 180)
            Text(String(localized: "Guests without samples")).font(.headline)
            TextField(String(localized: "Other names, separated by commas"), text: $additional)
                .textFieldStyle(.roundedBorder)
            Text(String(localized: "Guest names are choices during review only. With no references selected, voices are grouped without assigning names."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { app.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Identify speakers")) {
                    let names = MeetingParticipants(additional: additional).names
                    let scope = SpeakerRecognition.Scope(contacts: selected, local: selectedLocal, guests: names)
                    app.sheet = nil
                    app.startRecognition(note, scope: scope)
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 510)
    }
}
