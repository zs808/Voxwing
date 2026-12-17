import FinchEngine
import SwiftUI

struct SpeakerSheet: View {
    let app: Workspace
    let note: Meeting
    let speaker: Speaker
    private let activityDetail: String?
    @State private var name: String
    @State private var remember = false
    @State private var contact: UUID?
    @State private var department = ""
    @State private var saveReference = false
    private var canSaveReference: Bool {
        guard !note.localOnly, let sample, sample.end - sample.start >= 3, note.tracks.contains(sample.track),
              AudioCompression.lame != nil else { return false }
        let end = min(sample.end, sample.start + 6)
        return !note.utterances.contains { $0.track == sample.track && $0.speaker != speaker.id &&
            $0.start < end && $0.end > sample.start }
    }
    @State private var merge: String?
    @State private var playing = false
    @State private var confirming = false
    @State private var confirmingProfile = false
    @State private var preparing = false
    @State private var prepared: [Float]?
    @State private var preparationMessage = ""
    private var sample: Utterance? {
        note.utterances.filter { $0.speaker == speaker.id && !$0.overlap }
            .max { min(10, $0.end - $0.start) < min(10, $1.end - $1.start) }
    }
    private var vector: [Float]? { prepared ?? app.vectors[note.id]?[speaker.id] }
    private var savedTrack: AudioTrack? {
        guard !app.demo, !app.voiceStorageError, app.preferences.speakerSeparation,
              app.installed.contains(.speakers), let track = sample?.track, note.tracks.contains(track),
              !note.utterances.contains(where: { $0.speaker == speaker.id && $0.track != track }) else { return nil }
        return track
    }

    init(app: Workspace, note: Meeting, speaker: Speaker) {
        self.app = app
        self.note = note
        self.speaker = speaker
        activityDetail = SpeakerActivity(note).stats[speaker.id]?.detail
        _name = State(initialValue: speaker.name)
    }

    var body: some View {
        EditorSheet(title: speaker.label, icon: speaker.isNoise ? "speaker.slash" : "person.crop.circle",
                    action: speaker.isNoise ? String(localized: "Restore as speaker") : merge == nil ? String(localized: "Save") : String(localized: "Merge…"),
                    enabled: !preparing && (merge != nil || !remember || !name.trimmed.isEmpty), commit: submit) {
            if let sample {
                HStack(alignment: .top, spacing: 10) {
                    if !note.tracks.isEmpty {
                        Button(playing && app.player.playing ? String(localized: "Pause") : String(localized: "Listen"),
                               systemImage: playing && app.player.playing ? "pause.fill" : "play.fill") {
                            if playing && app.player.playing { app.player.pause(); playing = false }
                            else { app.play(note, from: sample.start, for: min(12, max(2, sample.end - sample.start))); playing = true }
                        }.labelStyle(.iconOnly).buttonStyle(.glassProminent).buttonBorderShape(.circle)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("“" + sample.text + "”").lineLimit(4).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        Text(ClockText.time(sample.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(Wing.color(speaker).opacity(0.09), in: .rect(cornerRadius: 12))
            }
            if speaker.isNoise {
                Hint(String(localized: "Marked noise is hidden from speakers and text recaps. The recording and transcript are preserved."))
            } else if merge == nil {
                if contact == nil, let guess = speaker.suggestedName {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(String(format: String(localized: "Could this be %@?"), "\(guess)")).font(.headline)
                            if let reason = speaker.suggestionReason {
                                Text(reason).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Button(String(localized: "Use name")) { name = guess }.buttonStyle(.glass)
                    }
                }
                TextField(speaker.isMe ? String(localized: "You") : String(localized: "Speaker name"), text: $name).textFieldStyle(.roundedBorder)
                    .controlSize(.large).accessibilityLabel(String(localized: "Speaker name"))
                    .disabled(contact != nil)
                let choices = app.nameOptions(for: note)
                if !choices.isEmpty && contact == nil {
                    Menu(String(localized: "Choose a name")) {
                        ForEach(choices, id: \.self) { person in
                            Button(person) { name = person }
                        }
                    }.fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    if let vector, let saved = app.knownVoices.first(where: { $0.samples.contains(vector) }) {
                        Text(String(format: String(localized: "This sample is already saved as %@. Edits here apply to this meeting only."), "\(saved.name)"))
                    } else if vector != nil && !app.voiceStorageError {
                        Toggle(String(localized: "Remember this voice on this Mac"), isOn: $remember).toggleStyle(.checkbox)
                            .onChange(of: remember) { _, enabled in if !enabled { contact = nil; saveReference = false } }
                        if remember {
                            Picker(String(localized: "Save sample to"), selection: $contact) {
                                Text(String(localized: "New contact")).tag(UUID?.none)
                                ForEach(app.knownVoices) { person in
                                    Text(person.displayName).tag(Optional(person.id))
                                }
                            }
                            .onChange(of: contact) { _, id in
                                if let person = app.knownVoices.first(where: { $0.id == id }) { name = person.name }
                            }
                            if contact == nil {
                                TextField(String(localized: "Department (optional)"), text: $department)
                                    .textFieldStyle(.roundedBorder)
                            }
                            if canSaveReference {
                                Toggle(String(localized: "With consent, save or replace the first 6 seconds for optional model matching"), isOn: $saveReference)
                                    .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Text(String(localized: "With permission, save a voice profile to suggest this name in future meetings. You can forget it in Settings."))
                    } else if preparing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(String(localized: "Checking saved audio on this Mac…"))
                            Button(String(localized: "Stop")) { app.cancel(note.id) }.buttonStyle(.link)
                        }
                    } else if !preparationMessage.isEmpty {
                        Text(preparationMessage)
                    } else if let track = savedTrack {
                        Button(String(localized: "Prepare voice from saved audio")) { prepare(track) }.buttonStyle(.link)
                        Text(String(localized: "Check for a single voice in these lines. Nothing is saved until you choose to remember it."))
                    } else {
                        Text(String(localized: "This name updates the transcript, summary and tasks in this meeting. To remember a voice, use speaker separation on audio with enough solo speech."))
                    }
                }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !speaker.isNoise && note.speakers.contains(where: { $0.id != speaker.id && !$0.isNoise }) {
                Divider()
                Picker(String(localized: "Same person as"), selection: $merge) {
                    Text(String(localized: "Keep separate")).tag(String?.none)
                    ForEach(note.speakers.filter { $0.id != speaker.id && !$0.isNoise }) { person in
                        Text(person.label).tag(Optional(person.id))
                    }
                }
            }
            if !speaker.isNoise && merge == nil {
                HStack {
                    NoiseAction(app: app, note: note, speaker: speaker, closeSheet: true)
                        .buttonStyle(.link).disabled(remember || preparing || name != speaker.name)
                    Spacer()
                    if let activityDetail {
                        Text(activityDetail).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onDisappear {
            if playing { app.player.pause() }
            if preparing { app.cancel(note.id) }
        }
        .confirmationDialog(String(format: String(localized: "Remember this voice as %@?"), "\(name.trimmed)"), isPresented: $confirmingProfile, titleVisibility: .visible) {
            Button(String(localized: "Save voice and name")) { save() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Save a voice profile only with this person’s permission. It will be used to suggest their name in future meetings on this Mac."))
        }
        .confirmationDialog(String(localized: "Combine these speakers throughout this meeting?"), isPresented: $confirming, titleVisibility: .visible) {
            if let merge {
                Button(String(format: String(localized: "Merge into %@"), "\(note.label(merge))"), role: .destructive) {
                    app.change(note.id) { $0.mergeSpeaker(speaker.id, into: merge) }
                    app.vectors[note.id]?[speaker.id] = nil
                    app.vectors[note.id]?[merge] = nil
                    app.sheet = nil
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
    }

    private func submit() {
        if speaker.isNoise {
            app.markNoise(false, speakers: [speaker.id], in: note)
            app.sheet = nil
            return
        }
        if merge != nil { confirming = true; return }
        if remember { confirmingProfile = true; return }
        save()
    }

    private func prepare(_ track: AudioTrack) {
        guard let vault = app.vault, app.busy[note.id] == nil, !app.screenLocked else { return }
        let selection = note.utterances.filter { $0.speaker == speaker.id && !$0.overlap }
            .map { VoiceText(start: $0.start, end: $0.end, text: "") }
        preparing = true
        app.run(note.id, String(localized: "Checking saved voice")) {
            defer { preparing = false }
            let result = try await app.voices.diarize(vault.audio(track, for: note.id))
            try Task.checkCancellation()
            guard !app.screenLocked, app.meeting(note.id)?.utterances == note.utterances,
                  app.preferences.speakerSeparation else { return }
            prepared = result.enrollmentVector(for: selection)
            if prepared == nil {
                preparationMessage = String(localized: "Voxwing couldn’t isolate one consistent voice with three seconds of solo speech. You can still name this speaker.")
            }
        }
    }

    private func save() {
        if remember {
            guard let vector, !app.screenLocked else { return }
            do {
                var audio: Data?
                if saveReference {
                    guard canSaveReference, let sample, let vault = app.vault, let current = app.meeting(note.id),
                          !current.localOnly, current.utterances == note.utterances else { throw Workspace.WorkflowError.edited }
                    audio = try AudioCompression.reference(from: vault.audio(sample.track, for: note.id),
                                                           start: sample.start, duration: sample.end - sample.start)
                }
                try app.enroll(name: String(name.prefix(120)), vector: vector, contact: contact,
                               department: department, reference: audio)
            }
            catch { app.report(error); return }
        }
        app.change(note.id) { $0.rename(speaker.id, to: name) }
        app.sheet = nil
    }
}

struct LineSheet: View {
    let app: Workspace
    let note: Meeting
    let phrase: Utterance
    @State private var text: String
    @State private var speaker: String
    @State private var newName = ""

    init(app: Workspace, note: Meeting, phrase: Utterance) {
        self.app = app
        self.note = note
        self.phrase = phrase
        _text = State(initialValue: phrase.text)
        _speaker = State(initialValue: phrase.speaker)
    }

    var body: some View {
        EditorSheet(title: String(localized: "Edit transcript · ") + note.transcriptTime(phrase.start), icon: "quote.bubble",
                    enabled: !text.trimmed.isEmpty, commit: save) {
            Picker(String(localized: "Speaker"), selection: $speaker) {
                ForEach(note.speakers.filter { !$0.isNoise || $0.id == phrase.speaker }) { Text($0.label).tag($0.id) }
                Divider()
                Text(String(localized: "New speaker…")).tag("")
            }
            if speaker.isEmpty { TextField(String(localized: "Name (optional)"), text: $newName).textFieldStyle(.roundedBorder) }
            EditorBox(text: $text, hint: String(localized: "What was said?"), height: 134)
            Text(String(localized: "Changing the speaker will also update tasks assigned from this line. Regenerate the summary to revise its wording."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        app.change(note.id) { note in
            guard let index = note.utterances.firstIndex(where: { $0.id == phrase.id }) else { return }
            if speaker != phrase.speaker {
                let id = speaker.isEmpty ? note.addSpeaker(name: String(newName.prefix(120))) : speaker
                note.reassign(phrase.id, to: id)
            }
            note.utterances[index].text = text.trimmed
            note.utterances[index].edited = true
        }
        if speaker != phrase.speaker {
            app.vectors[note.id]?[phrase.speaker] = nil
            app.vectors[note.id]?[speaker] = nil
        }
        app.sheet = nil
    }
}
