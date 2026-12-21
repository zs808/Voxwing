import FinchEngine
import SwiftUI

struct RegroupParticipants {
    let contacts: [KnownVoice]
    let available: Set<UUID>
    var selected: Set<UUID>

    init(note: Meeting, directory: [KnownVoice]) {
        contacts = directory.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        let ready = contacts.filter { $0.hasReviewAudio && !$0.name.trimmed.isEmpty }
        available = Set(ready.map(\.id))
        if let roster = note.voiceContactIDs {
            selected = roster.intersection(available)
        } else {
            let names = Set(note.invitees + note.speakers.filter(\.isIndividual).map(\.name))
            let grouped = Dictionary(grouping: directory, by: \.name)
            selected = Set(ready.filter { names.contains($0.name) && grouped[$0.name]?.count == 1 }.map(\.id))
        }
    }

    var valid: Bool {
        selected.count >= 2 && selected.isSubset(of: available) &&
            Set(contacts.filter { selected.contains($0.id) }.map(\.displayName)).count == selected.count
    }
}

struct VoiceRegroupSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var roster: RegroupParticipants
    @State private var query = ""
    @State private var thisMeeting: Bool
    @State private var localSelection: Set<String>
    @State private var playback = Playback()
    @State private var listening: UUID?
    private let choices: [String: [Utterance]]
    private let activeSamples: Set<UUID>
    private let localSpeakers: [Speaker]

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        let directory = RegroupParticipants(note: note, directory: app.knownVoices)
        _roster = State(initialValue: directory)
        let samples = note.meetingVoiceChoices
        choices = samples
        // A mixed group can be restored later. Do not erase its dormant
        // samples when saving changes to the displayed participants.
        let saved = note.meetingVoiceSamples ?? []
        let visibleSamples = samples.values.flatMap { $0.filter { saved.contains($0.id) } }
        activeSamples = Set(visibleSamples.map(\.id))
        let selected = Set(visibleSamples.map(\.speaker))
        _localSelection = State(initialValue: selected.intersection(samples.keys))
        _thisMeeting = State(initialValue: !selected.isEmpty || directory.available.count < 2)
        localSpeakers = note.speakers.filter { samples[$0.id] != nil }.sorted {
            if selected.contains($0.id) != selected.contains($1.id) { return selected.contains($0.id) }
            return !$0.name.isEmpty && $1.name.isEmpty
        }
    }

    private var ready: Bool {
        if thisMeeting {
            return app.canUseMeetingVoices(note) && (!localSelection.isEmpty || !activeSamples.isEmpty)
        }
        return app.canRegroupVoices && roster.valid && app.busy[note.id] == nil && note.state != .recording
    }

    var body: some View {
        EditorSheet(title: String(localized: "Regroup by voice"), icon: "arrow.triangle.branch",
                    action: thisMeeting && localSelection.isEmpty && !activeSamples.isEmpty
                        ? String(localized: "Clear meeting samples") : String(localized: "Regroup locally"),
                    enabled: ready, width: 524, commit: submit) {
            Picker(String(localized: "Voice samples"), selection: $thisMeeting) {
                Text(String(localized: "This meeting")).tag(true)
                Text(String(localized: "Voice contacts")).tag(false)
            }.pickerStyle(.segmented).labelsHidden()
            VStack(alignment: .leading, spacing: 5) {
                Text(note.title).font(.headline).lineLimit(1)
                Hint(thisMeeting
                    ? String(localized: "Listen and select one or more speakers. Only checked samples from this meeting are used.")
                    : String(localized: "Choose who was there. Only these voices will be compared on this Mac for this run."))
            }
            if thisMeeting { meetingPicker } else { directoryPicker }
            VStack(alignment: .leading, spacing: 5) {
                Hint(thisMeeting ? String(localized: "Check all groups, including named speakers. Move only confident matches and keep confirmed samples and manual edits in place.")
                     : String(localized: "Split mixed speakers and combine matching turns. Confirmed examples, uncertain turns, text and timestamps stay in place."))
                Hint(note.previousTranscript == nil
                     ? String(localized: "Undo from the transcript or More. Your voice contacts stay unchanged.")
                     : String(localized: "If turns move, this will replace the previous undo copy. Your voice contacts stay unchanged."))
            }
        }
        .onChange(of: app.knownVoices) {
            let selected = roster.selected
            roster = RegroupParticipants(note: note, directory: app.knownVoices)
            roster.selected = selected.intersection(roster.available)
        }
        .onChange(of: thisMeeting) { query = ""; playback.close() }
        .onDisappear { playback.close() }
        .onChange(of: app.screenLocked) { if app.screenLocked { playback.close(); app.sheet = nil } }
    }

    @ViewBuilder private var meetingPicker: some View {
        if !app.installed.contains(.turnReview) {
            Hint(String(localized: "Install CAM++ and ERes2NetV2 in Voices to match this meeting locally."))
            Button(String(localized: "Voice settings")) { app.sheet = .settings(.voices) }
        } else if localSpeakers.isEmpty {
            Hint(String(localized: "Choose clear solo speech of at least 1.5 seconds for each speaker. No turns were moved."))
        } else {
            HStack {
                Text(String(format: String(localized: "Participants · %@ selected"), localSelection.count.formatted())).fontWeight(.medium)
                Spacer()
                Button(String(localized: "Clear")) { localSelection.removeAll() }.buttonStyle(.link)
            }
            if localSpeakers.count > 8 {
                TextField(String(localized: "Search speakers"), text: $query).textFieldStyle(.roundedBorder)
            }
            let visible = localSpeakers.filter { query.trimmed.isEmpty || $0.label.localizedStandardContains(query.trimmed) }
            SheetList(horizontal: 8, vertical: 4) {
                ForEach(visible) { speaker in
                    if let sample = choices[speaker.id]?.first {
                        MeetingSampleRow(app: app, note: note, line: sample, label: speaker.label,
                            selected: $localSelection[includes: speaker.id], playback: playback, listening: $listening)
                    }
                }
                if visible.isEmpty { Text(String(localized: "No results")) }
            }.id(query.trimmed)
                .frame(height: min(222, CGFloat(localSpeakers.count * 36 + 6)))
                .background(.background.secondary, in: .rect(cornerRadius: 12))
        }
    }

    private var directoryPicker: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(String(format: String(localized: "Participants · %@ selected"), roster.selected.count.formatted()))
                    .fontWeight(.medium)
                Spacer()
                Button(String(localized: "Select all available")) { roster.selected = roster.available }
                    .disabled(roster.available.isEmpty || roster.available == roster.selected)
                Button(String(localized: "Clear")) { roster.selected.removeAll() }
                    .disabled(roster.selected.isEmpty)
            }.buttonStyle(.link)
            if roster.contacts.count > 8 {
                TextField(String(localized: "Search by name or department"), text: $query).textFieldStyle(.roundedBorder)
            }
            let visible = roster.contacts.filter { query.trimmed.isEmpty || $0.displayName.localizedStandardContains(query.trimmed) }
            if !roster.contacts.isEmpty {
                SheetList(horizontal: 10, vertical: 6) {
                    ForEach(visible) { person in
                        let usable = roster.available.contains(person.id)
                        Toggle(isOn: $roster.selected[includes: person.id]) {
                            HStack(spacing: 8) {
                                Text(person.displayName).lineLimit(1).help(person.displayName)
                                Spacer()
                                if usable {
                                    Image(systemName: "waveform").foregroundStyle(.secondary)
                                } else {
                                    Text(String(localized: "Needs voice samples")).foregroundStyle(.secondary).font(.callout)
                                }
                            }.contentShape(.rect)
                        }.toggleStyle(.checkbox).disabled(!usable)
                    }
                    if visible.isEmpty { Text(String(localized: "No results")).foregroundStyle(.secondary) }
                }.id(query.trimmed)
                    .frame(height: min(222, CGFloat(roster.contacts.count * 36)))
                    .background(.background.secondary, in: .rect(cornerRadius: 12))
            }
            if !app.canRegroupVoices || roster.available.count < 2 {
                HStack {
                    Hint(String(localized: "Enable voice matching and local turn review, then confirm samples for at least two people."))
                    Button(String(localized: "Voice settings")) { app.sheet = .settings(.voices) }.fixedSize()
                }
            } else if !roster.valid {
                Hint(String(localized: "Choose at least two distinct participants with usable voice samples."))
            }
        }
    }

    private func submit() {
        guard ready, case .regroupVoices(let id) = app.sheet, id == note.id, app.meeting(id) == note else { return }
        app.sheet = nil
        if thisMeeting {
            let old = activeSamples
            let samples = Set(localSelection.flatMap { speaker -> [UUID] in
                guard let rows = choices[speaker], let first = rows.first else { return [] }
                let kept = rows.map(\.id).filter(old.contains)
                return kept.isEmpty ? [first.id] : kept
            })
            app.selectMeetingVoices(id, samples: samples, replacing: old, targets: localSelection)
        } else {
            app.regroupVoices(id, selected: roster.selected)
        }
    }
}

extension Workspace {
    var canRegroupVoices: Bool {
        !demo && !screenLocked && !voiceStorageError && preferences.matchVoices && preferences.voiceReview &&
            installed.contains(.turnReview)
    }

    var voiceSourceTimelines: [UUID: RecordingEdit] {
        meetings.reduce(into: [:]) { map, item in
            if let edit = item.recordingEdit { map[item.id] = edit }
        }
    }

    func regroupVoices(_ id: UUID, selected: Set<UUID>) {
        guard canRegroupVoices, let note = meeting(id), note.state != .recording,
              !note.tracks.isEmpty, !note.utterances.isEmpty, let vault else { return }
        let contacts = knownVoices
        let timelines = voiceSourceTimelines
        let enhanced = preferences.workflow.voicesEnhanced
        run(id, String(localized: "Regrouping speakers on this Mac")) { [self] in
            do {
                var result = try await TurnReview.regroup(note, vault: vault, directory: contacts,
                                                          selected: selected, enhanced: enhanced,
                                                          timelines: timelines, backend: preferences.voiceBackend, progress: progress(id))
                if preferences.detectsNoise(for: note) {
                    let marks = try await BackgroundNoise.detect(result.meeting, vault: vault, directory: contacts,
                                                                  timelines: timelines)
                    result = result.markingNoise(marks)
                }
                try Task.checkCancellation()
                guard canRegroupVoices, contacts == knownVoices, meeting(id) == note,
                      enhanced == preferences.workflow.voicesEnhanced else { throw WorkflowError.edited }
                guard result.meeting != note else {
                    notify(String(localized: "No confident changes. Previous version kept."), icon: "info.circle.fill")
                    return
                }
                try commitGrouping(result.meeting, replacing: note)
                let addedNoise = result.meeting.noiseIDs.subtracting(note.noiseIDs).count
                if result.changed == 0, addedNoise > 0 {
                    notify(String(format: String(localized: "Moved %@ speaker labels to Noise. Listen or restore there."), addedNoise.formatted()))
                    return
                }
                if result.changed == 0 {
                    notify(String(localized: "Updated voice suggestions. Speaker assignments are unchanged."))
                    return
                }
                notify(String(format: String(localized: "Matched %@ turns · moved %@ · %@ still unnamed · Undo in transcript"),
                              result.matched.formatted(), result.changed.formatted(), result.unnamed.formatted()))
            } catch {
                if !Task.isCancelled { report(error) }
            }
        }
    }

    /// Keep the old transcript and undo version in memory if the encrypted write fails.
    func commitGrouping(_ next: Meeting, replacing source: Meeting) throws {
        guard !screenLocked, let vault, next.id == source.id, let i = meetings.firstIndex(where: { $0.id == source.id }),
              meetings[i] == source, !dirty.contains(source.id) else { throw WorkflowError.edited }
        try vault.save(next)
        autosaves.removeValue(forKey: source.id)?.cancel()
        meetings[i] = next
        do { try index?.update(next) } catch { index = nil }
        resetTranscriptView(for: source.id)
        vectors[source.id] = nil
        answers[source.id] = nil
        answers[libraryChat] = nil
    }
}
