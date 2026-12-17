import AVFoundation
import FinchEngine
import SwiftUI

/// Playback is local and transient. A contact's embedding cannot be played as audio.
@MainActor @Observable
final class VoiceReferencePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var contactID: UUID?
    @ObservationIgnored private var player: AVAudioPlayer?

    func toggle(_ person: KnownVoice) throws {
        let wasPlaying = contactID == person.id
        stop()
        guard !wasPlaying, let data = person.referenceMP3 else { return }
        let next = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue)
        next.delegate = self
        guard next.play() else { throw AudioFiles.Failure.conversion }
        player = next
        contactID = person.id
    }

    func stop() {
        player?.delegate = nil
        player?.stop()
        player = nil
        contactID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(ObjectIdentifier(player))
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finished(ObjectIdentifier(player))
    }

    private nonisolated func finished(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let current = self?.player, ObjectIdentifier(current) == id else { return }
            self?.stop()
        }
    }
}

struct VoiceDirectory: View {
    @Bindable var app: Workspace
    @State private var filter = ""
    @State private var editing: KnownVoice?
    @State private var source: Meeting?
    private var preview: VoiceReferencePlayer { app.referencePlayer }

    private var people: [KnownVoice] {
        app.knownVoices.filter { filter.trimmed.isEmpty || $0.displayName.localizedStandardContains(filter.trimmed) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        Section(String(localized: "Voice contacts")) {
            Menu(String(localized: "Add voices from meeting"), systemImage: "person.crop.circle.badge.plus") {
                let available = app.meetings.filter { !$0.tracks.isEmpty && $0.state != .recording &&
                    $0.speakers.contains(where: { !$0.isNoise && !$0.name.trimmed.isEmpty }) }
                if available.isEmpty { Text(String(localized: "Name a speaker in this meeting first.")) }
                ForEach(available) { note in
                    Button(note.title + " · " + note.startedAt.formatted(date: .abbreviated, time: .shortened)) {
                        preview.stop()
                        source = note
                    }
                        .disabled(app.busy[note.id] != nil)
                }
            }.disabled(app.demo || app.voiceStorageError)
            if app.knownVoices.isEmpty {
                Hint(String(localized: "There are no saved voices on this Mac."))
            } else {
                TextField(String(localized: "Search by name or department"), text: $filter)
                ForEach(people) { person in
                    HStack {
                        Image(systemName: "person.wave.2").foregroundStyle(.tint)
                        VStack(alignment: .leading) {
                            Text(person.displayName).fontWeight(.medium).lineLimit(2)
                            HStack {
                                Text(person.samples.count == 1 ? String(localized: "1 voice sample") :
                                     String(format: String(localized: "%@ voice samples"), "\(person.samples.count)"))
                                Text(person.enrolled, style: .date)
                                if person.referenceMP3 != nil {
                                    Text(String(localized: "Voice reference"))
                                } else {
                                    Text(String(localized: "Voiceprint only"))
                                }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if person.referenceMP3 != nil {
                            let playing = preview.contactID == person.id
                            Button(playing ? String(localized: "Stop") : String(localized: "Listen"),
                                   systemImage: playing ? "stop.circle.fill" : "play.circle.fill") {
                                guard !app.screenLocked else { return }
                                if app.player.playing { app.player.pause() }
                                do { try preview.toggle(person) }
                                catch { app.report(error) }
                            }
                            .buttonStyle(.plain).labelStyle(.iconOnly).font(.title2).foregroundStyle(.tint)
                            .accessibilityLabel(String(format: playing ? String(localized: "Stop playing %@") :
                                String(localized: "Listen to %@’s voice reference"), person.displayName))
                            .help(playing ? String(localized: "Stop") : String(localized: "Listen to voice reference"))
                        }
                        Button(String(localized: "Edit…")) { preview.stop(); editing = person }
                        Button(String(localized: "Forget…"), role: .destructive) {
                            preview.stop()
                            app.confirmation = .voice(person.id)
                        }
                    }
                }
                if app.knownVoices.contains(where: { $0.referenceMP3 == nil }) {
                    Hint(String(localized: "To listen to a voiceprint-only contact, add samples from a meeting and keep a short audio sample."))
                }
            }
            Hint(String(localized: "For a saved meeting, choose More → Match saved voices again. This uses local audio without transcribing again."))
        }
        .onDisappear { preview.stop() }
        .onChange(of: filter) { _, _ in preview.stop() }
        .onChange(of: app.knownVoices) { _, _ in preview.stop() }
        .sheet(item: $editing) { person in
            VoiceContactEditor(app: app, original: person)
        }
        .sheet(item: $source) { note in
            VoiceEnrollmentSheet(app: app, note: note)
        }
    }
}

struct VoiceContactEditor: View {
    let app: Workspace
    let original: KnownVoice
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var department: String
    @State private var removeReference = false
    @State private var error = ""

    init(app: Workspace, original: KnownVoice) {
        self.app = app
        self.original = original
        _name = State(initialValue: original.name)
        _department = State(initialValue: original.department ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Edit voice contact")).font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(String(localized: "Speaker name"))
                    TextField(String(localized: "Speaker name"), text: $name).labelsHidden()
                }
                GridRow {
                    Text(String(localized: "Department (optional)"))
                    TextField(String(localized: "Department (optional)"), text: $department).labelsHidden()
                }
            }
            if original.referenceMP3 != nil {
                Toggle(String(localized: "Delete the voice reference and keep local voiceprints"), isOn: $removeReference)
                    .toggleStyle(.checkbox)
            }
            Hint(String(localized: "Changes apply to future matches. Confirmed names in past meetings stay unchanged."))
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    do {
                        try app.editVoice(original, name: name, department: department, removeReference: removeReference)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(name.trimmed.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 410)
    }
}

extension Workspace {
    func editVoice(_ original: KnownVoice, name: String, department: String, removeReference: Bool = false) throws {
        guard !screenLocked, let vault, !voiceStorageError, let name = name.nonEmpty,
              let index = knownVoices.firstIndex(of: original) else { throw WorkflowError.edited }
        var updated = knownVoices
        updated[index].name = String(name.prefix(120))
        updated[index].department = String(department.trimmed.prefix(80)).nonEmpty
        if removeReference { updated[index].referenceMP3 = nil }
        try vault.saveVoices(updated)
        knownVoices = updated
    }

    func compareWithAstra(_ note: Meeting, engine: NotebookIntelligence, vault: NotebookVault,
                          speakerLimit: Int? = nil, enhanced: Bool? = nil) async throws -> (merges: [String: String], breakdown: SpeakerMergeBreakdown) {
        let id = note.id
        let job = jobIDs[id]
        voiceComparisonStarted[id] = Date()
        defer { if jobIDs[id] == job { voiceComparisonStarted[id] = nil } }
        return try await engine.compareVoices(note, vault: vault, speakerLimit: speakerLimit,
            enhanced: enhanced ?? preferences.workflow.voicesEnhanced, progress: progress(id))
    }

    func alignSpeakers(_ id: UUID, using plan: SpeakerMergePlan, speakerLimit: Int? = nil) {
        guard let note = meeting(id), let vault, !demo, !screenLocked, note.state != .recording,
              note.speakers.count > 1, !note.tracks.isEmpty, !note.utterances.isEmpty else { return }
        run(id, plan.status) { [self] in
            try Task.checkCancellation()
            guard !screenLocked, meeting(id) == note else { throw WorkflowError.edited }
            let merges: [String: String]
            var breakdown: SpeakerMergeBreakdown?
            switch plan {
            case .local:
                guard installed.contains(.speakers) else { throw WorkflowError.edited }
                merges = try await FileTranscriber(voices: voices).alignRecording(note, vault: vault, speakerLimit: speakerLimit,
                    enhanced: preferences.workflow.voicesEnhanced)
                guard installed.contains(.speakers) else { throw WorkflowError.edited }
            case .astra(let engine):
                let result = try await compareWithAstra(note, engine: engine, vault: vault, speakerLimit: speakerLimit)
                merges = result.merges
                breakdown = result.breakdown
            }
            try Task.checkCancellation()
            guard !screenLocked, meeting(id) == note else { throw WorkflowError.edited }
            guard !merges.isEmpty else {
                notify(String(localized: "No clear cross-clip matches. The transcript is unchanged."))
                return
            }
            change(id) { $0.applySpeakerMerges(merges, breakdown: breakdown) }
            vectors[id] = nil
            answers[id] = nil
            answers[libraryChat] = nil
            notify(String(format: String(localized: "Merged %@ labels. %@ remain. Original numbers are kept."),
                          merges.count.formatted(), (note.speakers.count - merges.count).formatted()))
        }
    }

    /// Matching is independent of the selected cross-clip merge method. A
    /// missing voice sample must not prevent finishing the recap.
    func matchRemainingVoices(_ id: UUID, settings: Preferences) async throws {
        if var note = meeting(id), note.voiceContactIDs != nil, settings.workflow.file(for: note).separate {
            let original = note.speakers
            note.suggestParticipants()
            if note.speakers != original { change(id) { $0.speakers = note.speakers } }
        }
        guard settings.matchVoices, preferences.matchVoices, installed.contains(.speakers),
              let source = meeting(id), let vault, !source.matchingContacts(knownVoices).isEmpty,
              source.speakers.contains(where: { $0.needsName && $0.voiceSuggestion != true }) else { return }
        let contacts = knownVoices
        busy[id] = String(localized: "Matching saved voices locally")
        do {
            let result = try await FileTranscriber(voices: voices).rematch(source, vault: vault, contacts: contacts,
                enhanced: settings.workflow.voicesEnhanced, keepingSuggestions: true)
            try Task.checkCancellation()
            guard !screenLocked, contacts == knownVoices, preferences.matchVoices,
                  let current = meeting(id), current.speakers == source.speakers, current.utterances == source.utterances,
                  current.voiceContactIDs == source.voiceContactIDs else { throw WorkflowError.edited }
            if result.count > 0 { change(id) { $0.speakers = result.speakers } }
        } catch let error as WorkflowError { throw error }
        catch {
            try Task.checkCancellation()
            change(id) { $0.warn(error.localizedDescription) }
        }
    }

    func rematchVoices(_ id: UUID) {
        guard let note = meeting(id), let vault, !demo, !screenLocked, note.state != .recording,
              installed.contains(.speakers), preferences.matchVoices, !knownVoices.isEmpty else { return }
        let contacts = knownVoices
        run(id, String(localized: "Matching saved voices locally")) { [self] in
            let result = try await FileTranscriber(voices: voices).rematch(note, vault: vault, contacts: contacts,
                enhanced: preferences.workflow.voicesEnhanced)
            try Task.checkCancellation()
            guard !screenLocked, preferences.matchVoices, installed.contains(.speakers),
                  contacts == knownVoices, let current = meeting(id), current.speakers == note.speakers,
                  current.utterances == note.utterances, current.tracks == note.tracks,
                  current.voiceContactIDs == note.voiceContactIDs else { throw WorkflowError.edited }
            change(id) { $0.speakers = result.speakers }
            notify(String(format: String(localized: "%@ voice matches. Review suggestions in the transcript."), "\(result.count)"))
        }
    }
}
