import FinchEngine
import SwiftUI

/// Match only a name the user entered or picked in this sheet. Opening a
/// speaker, receiving a voice suggestion or importing a transcript never merges.
struct SpeakerMergeSelection {
    private(set) var automatic: Speaker?
    private(set) var manual: String?
    private var separateName: String?
    var id: String? { manual ?? automatic?.id }

    static func match(_ name: String, for source: Speaker, in note: Meeting, directory: [KnownVoice]) -> Speaker? {
        guard let key = name.nonEmpty, key != source.name.trimmed, source.isIndividual, !source.isMe else { return nil }
        let matches = note.speakers.filter { $0.id != source.id && $0.isIndividual && $0.name.trimmed == key }
        guard matches.count == 1, let target = matches.first, !target.isMe else { return nil }
        let people = directory.filter { $0.name.trimmed == key || $0.displayName.trimmed == key }
        guard people.count < 2 else { return nil }
        if let id = target.confirmedVoiceID, people.first?.id != id { return nil }
        return target
    }

    /// Creating a second contact with this name expresses a different identity.
    func target(creatingContact: Bool, directory: [KnownVoice]) -> Speaker? {
        guard let automatic else { return nil }
        if creatingContact && directory.contains(where: { $0.name.trimmed == automatic.name.trimmed }) { return nil }
        return automatic
    }

    mutating func update(_ name: String, for source: Speaker, in note: Meeting, directory: [KnownVoice]) {
        guard name.trimmed != separateName, manual == nil else { return }
        separateName = nil
        automatic = Self.match(name, for: source, in: note, directory: directory)
    }

    mutating func select(_ id: String?, for name: String) {
        manual = id
        automatic = nil
        separateName = id == nil ? name.trimmed : nil
    }
}

struct SpeakerSheet: View {
    let app: Workspace
    let note: Meeting
    let speaker: Speaker
    private let activityDetail: String?
    @State private var name: String
    @State private var remember = false
    @State private var selectedPerson: UUID?
    @State private var learn = false
    private let meetingOptions: [Utterance]
    private let savedSamples: Set<UUID>
    @State private var useMeetingVoice: Bool
    @State private var selectedSamples: Set<UUID>
    @State private var sampleTarget: String?
    @State private var listening: UUID?
    private var showMeetingVoice: Bool {
        !meetingOptions.isEmpty && !remember && !learn && !preparing && app.canUseMeetingVoices(note)
    }
    private var roster: [KnownVoice] { note.matchingContacts(app.knownVoices) }
    private var learningTarget: KnownVoice? {
        guard !remember, !preparing, app.canLearnVoice(in: note), example != nil,
              selectedPerson != nil || name.trimmed != speaker.name,
              let person = VoiceLearning.contact(named: name, selected: selectedPerson, in: roster)
        else { return nil }
        return person
    }

    private func choose(_ label: String, person: UUID? = nil) {
        sampleTarget = nil
        name = label
        selectedPerson = person
        selection.update(label, for: speaker, in: note, directory: app.knownVoices)
    }
    @State private var contact: UUID?
    @State private var department = ""
    @State private var saveReference = true
    @State private var replacing: KnownVoice?
    private var existingReference: KnownVoice? {
        app.knownVoices.first { $0.id == contact && $0.referenceMP3 != nil }
    }
    private var canSaveReference: Bool {
        guard app.allowsReference(from: note), let sample, !sample.unsuitableVoice, sample.end - sample.start >= 3, note.tracks.contains(sample.track),
              AudioCompression.lame != nil else { return false }
        let end = min(sample.end, sample.start + 6)
        return !note.utterances.contains { $0.track == sample.track && $0.speaker != speaker.id &&
            $0.start < end && $0.end > sample.start }
    }
    @State private var selection = SpeakerMergeSelection()
    private var merge: String? { selection.manual }
    private var sameNameTarget: Speaker? {
        selection.target(creatingContact: remember && contact == nil, directory: app.knownVoices)
    }
    private var action: String {
        if speaker.isMixed { return String(localized: "Unmark mixed group") }
        if speaker.isNoise { return String(localized: "Restore as speaker") }
        if merge != nil { return String(localized: "Merge…") }
        if useMeetingVoice { return String(localized: "Save and match") }
        return sameNameTarget == nil ? String(localized: "Save") : String(localized: "Save and merge")
    }
    @State private var preview = Playback()
    @State private var confirming = false
    @State private var preparing = false
    @State private var prepared: [Float]?
    @State private var preparationMessage = ""
    private let sample: Utterance?
    private let mergeLabels: [String: String]
    private let mergeChoices: [Speaker]
    @State private var evidence: KnownVoice.Evidence?
    private var example: EnrollmentClip? { EnrollmentClip.example(in: note, speaker: speaker.id, preview: sample?.id) }
    private var vector: [Float]? { prepared }
    private var canPrepare: Bool {
        !app.demo && !app.voiceStorageError && app.installed.contains(.speakers) && !note.tracks.isEmpty && example != nil
    }

    init(app: Workspace, note: Meeting, speaker: Speaker, line: UUID? = nil) {
        self.app = app
        self.note = note
        self.speaker = speaker
        let examples = note.speakerExamples
        let focused = line.flatMap { id in note.utterances.first { $0.id == id && $0.speaker == speaker.id } }
        sample = focused ?? examples[speaker.id]
        var options = note.meetingVoiceChoices[speaker.id] ?? []
        if let id = sample?.id, let index = options.firstIndex(where: { $0.id == id }) {
            options.insert(options.remove(at: index), at: 0)
        }
        meetingOptions = options
        let selected = Set(options.filter { note.meetingVoiceSamples?.contains($0.id) == true }.map(\.id))
        savedSamples = selected
        _useMeetingVoice = State(initialValue: !selected.isEmpty && app.canUseMeetingVoices(note))
        let primary = options.first?.id == sample?.id ? options.first?.id : nil
        _selectedSamples = State(initialValue: selected.isEmpty ? Set([primary].compactMap { $0 }) : selected)
        let candidates = note.visibleSpeakers(excluding: note.shortTurnIDs).filter { $0.id != speaker.id && $0.isIndividual }
        mergeChoices = candidates
        let groups = Dictionary(grouping: candidates, by: \.label)
        var labels: [String: String] = [:]
        for person in candidates where (groups[person.label]?.count ?? 0) > 1 {
            let number = String(format: String(localized: "Speaker %@"), "\(person.color + 1)")
            let time = examples[person.id].map { " · " + ClockText.time($0.start) } ?? ""
            labels[person.id] = person.label + " · " + number + time
        }
        mergeLabels = labels
        activityDetail = SpeakerActivity(note).stats[speaker.id]?.detail
        _name = State(initialValue: speaker.name)
    }

    var body: some View {
        EditorSheet(title: speaker.label, icon: speaker.isMixed ? "person.2.fill" : speaker.isNoise ? "speaker.slash" : "person.crop.circle",
                    action: action,
                    enabled: !preparing && (merge != nil || !remember || !name.trimmed.isEmpty) &&
                        (!useMeetingVoice || !selectedSamples.isEmpty && showMeetingVoice), commit: submit) {
            if let sample {
                HStack(alignment: .top, spacing: 10) {
                    if !note.tracks.isEmpty {
                        Button {
                            if preview.playing && listening == sample.id { preview.pause(); return }
                            guard !app.screenLocked, let vault = app.vault else { return }
                            app.player.pause()
                            app.referencePlayer.stop()
                            var source = note
                            source.tracks = [sample.track]
                            do {
                                preview.close()
                                listening = sample.id
                                try preview.load(source, from: vault, preferEnhanced: app.preferences.workflow.voicesEnhanced)
                                preview.play(from: sample.start, for: min(10, sample.end - sample.start))
                            } catch { app.report(error) }
                        } label: {
                            let active = preview.playing && listening == sample.id
                            Label(active ? String(localized: "Pause") : String(localized: "Listen"),
                                  systemImage: active ? "pause.fill" : "play.fill")
                                .labelStyle(.iconOnly).foregroundStyle(.white).frame(width: 30, height: 30)
                                .background(Circle().fill(Color.indigo)).contentShape(Circle())
                        }.buttonStyle(.plain)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("“" + sample.text + "”").lineLimit(4).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        Text(ClockText.time(sample.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(Wing.color(speaker).opacity(0.09), in: .rect(cornerRadius: 12))
            }
            if speaker.isMixed {
                Hint(String(localized: "This group contains several voices. Recaps keep the words and use context for attribution. Edit a turn to assign it to a person."))
            } else if speaker.isNoise {
                if let gap = speaker.automaticNoiseGapDB {
                    Hint(String(format: String(localized: "Auto-marked · Brief speech at least %@ dB quieter than typical speech on this track."), gap.formatted()))
                }
                Hint(String(localized: "Marked noise is hidden from speakers and text recaps. The recording and transcript are preserved."))
            } else if merge == nil {
                if contact == nil, let guess = VoiceLearning.suggestion(for: speaker, in: app.knownVoices) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(String(format: String(localized: "Could this be %@?"), "\(guess)")).font(.headline)
                            if let reason = speaker.suggestionReason {
                                Text(reason).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Button(String(localized: "Use name")) {
                            choose(guess, person: speaker.voiceSuggestion == true ? speaker.suggestedVoiceID : nil)
                        }.buttonStyle(.glass)
                    }
                }
                TextField(speaker.isMe ? String(localized: "You") : String(localized: "Speaker name"),
                          text: Binding(get: { name }, set: { choose($0) })).textFieldStyle(.roundedBorder)
                    .controlSize(.large).accessibilityLabel(String(localized: "Speaker name"))
                    .disabled(contact != nil)
                let choices = app.nameOptions(for: note, excluding: speaker.id)
                if !choices.isEmpty && contact == nil {
                    Menu(String(localized: "Choose a name")) {
                        ForEach(roster.sorted { $0.displayName < $1.displayName }) { person in
                            Button(person.displayName) { choose(person.name, person: person.id) }
                        }
                        let other = choices.filter { label in !roster.contains { $0.name == label } }
                        if !roster.isEmpty && !other.isEmpty { Divider() }
                        ForEach(other, id: \.self) { person in
                            Button(person) { choose(person) }
                        }
                    }.fixedSize()
                }
                if showMeetingVoice {
                    Toggle(String(localized: "Check the entire meeting with all selected voices"), isOn: $useMeetingVoice)
                        .toggleStyle(.checkbox)
                }
                if useMeetingVoice {
                    MeetingSamplePicker(app: app, note: note, options: meetingOptions, current: sample?.id,
                                        samples: $selectedSamples, playback: preview, listening: $listening)
                } else {
                    directoryOptions
                }
            }
            if speaker.isIndividual && !mergeChoices.isEmpty {
                Divider()
                Picker(useMeetingVoice ? String(localized: "Assign selected samples to") :
                        sameNameTarget == nil ? String(localized: "Same person as") : String(localized: "Matching speaker"),
                       selection: Binding(get: { (useMeetingVoice ? sampleTarget : merge) ?? sameNameTarget?.id }, set: { id in
                           if useMeetingVoice {
                               sampleTarget = id
                               selection.select(nil, for: name)
                           } else {
                               selection.select(id, for: name)
                           }
                       })) {
                    Text(useMeetingVoice ? String(localized: "Current speaker") : String(localized: "Keep separate")).tag(String?.none)
                    ForEach(mergeChoices.filter { !(useMeetingVoice && $0.isMe) }) { person in
                        Text(mergeLabels[person.id] ?? person.label).tag(Optional(person.id))
                    }
                }
            }
            if merge == nil {
                HStack(spacing: 14) {
                    if !speaker.isMixed {
                        MixedAction(app: app, note: note, speaker: speaker, closeSheet: true)
                    }
                    if !speaker.isNoise {
                        NoiseAction(app: app, note: note, speaker: speaker, closeSheet: true)
                    }
                    Spacer(minLength: 0)
                    if let activityDetail {
                        Text(activityDetail).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.link).disabled(remember || preparing || name != speaker.name)
            }
        }
        .onDisappear {
            preview.close()
            if preparing { app.cancel(note.id) }
        }
        .confirmationDialog(String(localized: "Combine these speakers throughout this meeting?"), isPresented: $confirming, titleVisibility: .visible) {
            mergeActions
        }
    }

    @ViewBuilder private var directoryOptions: some View {
        if let target = learningTarget {
            Toggle(String(format: String(localized: "Improve %@’s local voiceprint with this speech"), target.displayName),
                   isOn: $learn).toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 5) {
            if learningTarget != nil && learn {
                Text(String(localized: "Only this preview is learned. Other turns stay out of your contacts."))
            } else if let vector, let saved = app.knownVoices.first(where: { $0.samples.contains(vector) }) {
                Text(String(format: String(localized: "This sample is already saved as %@. Edits here apply to this meeting only."), "\(saved.name)"))
            } else if vector != nil && !app.voiceStorageError {
                Toggle(String(localized: "Remember this voice on this Mac"), isOn: $remember).toggleStyle(.checkbox)
                    .onChange(of: remember) { _, enabled in if !enabled { contact = nil; saveReference = true } }
                if remember {
                    Picker(String(localized: "Save sample to"), selection: $contact) {
                        Text(String(localized: "New contact")).tag(UUID?.none)
                        ForEach(app.knownVoices) { person in
                            Text(person.displayName).tag(Optional(person.id))
                        }
                    }
                    .onChange(of: contact) { _, id in
                        replacing = nil
                        saveReference = true
                        if let person = app.knownVoices.first(where: { $0.id == id }) { choose(person.name, person: person.id) }
                    }
                    if contact == nil {
                        TextField(String(localized: "Department (optional)"), text: $department)
                            .textFieldStyle(.roundedBorder)
                    }
                    if canSaveReference {
                        if let existingReference {
                            Toggle(String(localized: "Replace the existing voice reference"), isOn: Binding(
                                get: { replacing == existingReference },
                                set: { replacing = $0 ? existingReference : nil }
                            )).toggleStyle(.checkbox)
                        } else {
                            Toggle(String(localized: "Save a voice reference (up to 6 seconds)"), isOn: $saveReference)
                                .toggleStyle(.checkbox)
                        }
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
            } else if canPrepare {
                Button(String(localized: "Prepare voice from saved audio")) { prepare() }.buttonStyle(.link)
                Text(String(localized: "Check for a single voice in these lines. Nothing is saved until you choose to remember it."))
            } else {
                Text(String(localized: "To save a voice, install speaker recognition and choose a recording with at least three seconds of solo speech."))
            }
        }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var mergeActions: some View {
        if let merge {
            Button(String(format: String(localized: "Merge into %@"), mergeLabels[merge] ?? note.label(merge)), role: .destructive) {
                let affected = Set(note.utterances.lazy.filter { $0.speaker == speaker.id }.map(\.id))
                app.change(note.id) { $0.mergeSpeaker(speaker.id, into: merge) }
                if app.meeting(note.id)?.speaker(speaker.id) == nil {
                    if !savedSamples.isEmpty && showMeetingVoice {
                        app.selectMeetingVoices(note.id, samples: [], replacing: savedSamples, targets: [])
                    }
                    app.retireLearning(in: note.id, lines: affected, name: note.speaker(merge)?.name)
                }
                app.vectors[note.id]?[speaker.id] = nil
                app.vectors[note.id]?[merge] = nil
                app.sheet = nil
            }
        }
        Button(String(localized: "Cancel"), role: .cancel) {}
    }

    private func submit() {
        if speaker.isMixed {
            app.markMixed(false, speaker: speaker, in: note)
            app.sheet = nil
            return
        }
        if speaker.isNoise {
            app.markNoise(false, speakers: [speaker.id], in: note)
            app.sheet = nil
            return
        }
        if merge != nil { confirming = true; return }
        save()
    }

    private func prepare() {
        guard let vault = app.vault, app.busy[note.id] == nil, !app.screenLocked else { return }
        guard let example else { return }
        let selection = [example]
        preparing = true
        let enhanced = app.preferences.workflow.voicesEnhanced
        app.run(note.id, String(localized: "Checking saved voice")) {
            defer { preparing = false }
            let result = try await FileTranscriber(voices: app.voices).samples(for: note, vault: vault, excerpts: selection,
                enhanced: enhanced)
            let proofs = try await EnrollmentClip.evidence(selection, note: note, vault: vault,
                enhanced: enhanced, dual: app.installed.contains(.turnReview))
            try Task.checkCancellation()
            guard !app.screenLocked, app.meeting(note.id)?.utterances == note.utterances else { return }
            evidence = proofs[example.id]
            prepared = VoiceMatcher.pooled(result.map(\.vector))
            if prepared != nil { remember = true }
            if prepared == nil {
                preparationMessage = String(localized: "Voxwing couldn’t isolate one consistent voice with three seconds of solo speech. You can still name this speaker.")
            }
        }
    }

    private func save() {
        let target = sameNameTarget
        var chosen = remember ? contact : selectedPerson
        if remember {
            guard let vector, !app.screenLocked else { return }
            do {
                try app.validateSpeaker(speaker, in: note, name: name, mergingInto: target)
                var audio: Data?
                let include = existingReference.map { $0 == replacing } ?? saveReference
                if include && canSaveReference {
                    guard let sample, let vault = app.vault, let current = app.meeting(note.id),
                          !current.localOnly, current.utterances == note.utterances else { throw Workspace.WorkflowError.edited }
                    audio = try AudioFiles.reference(note, track: sample.track, vault: vault, enhanced: evidence?.enhanced ?? false,
                                                           start: sample.start, duration: sample.end - sample.start)
                }
                chosen = try app.enroll(name: String(name.trimmed.prefix(120)), vector: vector, contact: contact,
                                        department: department, reference: audio, evidence: evidence) ?? contact
            }
            catch { app.report(error); return }
        }
        do {
            if useMeetingVoice || !savedSamples.isEmpty && showMeetingVoice {
                try app.validateSpeaker(speaker, in: note, name: name, mergingInto: target)
                if useMeetingVoice, let owner = sampleTarget ?? target?.id {
                    guard app.meeting(note.id) == note else { throw Workspace.WorkflowError.edited }
                    app.selectMeetingVoices(note.id, samples: selectedSamples, replacing: savedSamples,
                                            targets: [owner], assigningFrom: speaker.id)
                    app.sheet = nil
                    return
                }
                if name.trimmed != speaker.name || target != nil || chosen != nil {
                    let selected = meetingOptions.first { selectedSamples.contains($0.id) }
                    try app.confirmSpeaker(speaker, in: note, name: name, selected: chosen, mergingInto: target,
                                           preview: selected?.id ?? sample?.id, meetingOnly: true)
                }
                app.selectMeetingVoices(note.id, samples: useMeetingVoice ? selectedSamples : [],
                    replacing: savedSamples, targets: useMeetingVoice ? [target?.id ?? speaker.id] : [])
            } else {
                try app.confirmSpeaker(speaker, in: note, name: name, selected: chosen,
                                       learn: learn ? learningTarget : nil, mergingInto: target, preview: sample?.id)
            }
        }
        catch { app.report(error); return }
        app.sheet = nil
    }
}

struct LineSheet: View {
    private static let shortCode = "[short]"
    private let wasShort: Bool
    private let canLeaveShort: Bool
    private let choices: [Speaker]
    let app: Workspace
    let note: Meeting
    let phrase: Utterance
    @State private var text: String
    @State private var speaker: String
    @State private var newName = ""
    @State private var matchVoice: Bool
    private let eligible: Bool
    private var canMatch: Bool {
        eligible && (speaker.isEmpty || note.speaker(speaker).map { $0.isIndividual && !$0.isMe } == true)
    }

    init(app: Workspace, note: Meeting, phrase: Utterance) {
        self.app = app
        self.note = note
        self.phrase = phrase
        _text = State(initialValue: phrase.text)
        let shorts = note.shortTurnIDs
        let short = shorts.contains(phrase.id)
        wasShort = short
        canLeaveShort = short || (phrase.isShortTurnCandidate && note.hasSpeechTiming &&
            note.speaker(phrase.speaker).map { $0.isIndividual && !$0.isMe } == true &&
            note.confirmedVoiceExamples?.contains(phrase.id) != true && note.meetingVoiceSamples?.contains(phrase.id) != true)
        let visible = Set(note.visibleSpeakers(excluding: shorts).map(\.id))
        choices = note.speakers.filter {
            (!$0.isNoise || $0.id == phrase.speaker) && (visible.contains($0.id) || !$0.name.isEmpty)
        }
        _speaker = State(initialValue: short ? Self.shortCode : phrase.speaker)
        eligible = app.canUseMeetingVoices(note) &&
            note.meetingVoiceChoices[phrase.speaker]?.contains(where: { $0.id == phrase.id }) == true
        _matchVoice = State(initialValue: note.meetingVoiceSamples?.contains(phrase.id) == true)
    }

    var body: some View {
        EditorSheet(title: String(localized: "Edit transcript · ") + note.transcriptTime(phrase.start), icon: "quote.bubble",
                    enabled: !text.trimmed.isEmpty, commit: save) {
            Picker(String(localized: "Speaker"), selection: $speaker) {
                if canLeaveShort { Text(String(localized: "Short turn · speaker uncertain")).tag(Self.shortCode) }
                ForEach(choices) { Text($0.label).tag($0.id) }
                Divider()
                Text(String(localized: "New speaker…")).tag("")
            }
            if speaker.isEmpty { TextField(String(localized: "Name (optional)"), text: $newName).textFieldStyle(.roundedBorder) }
            EditorBox(text: $text, hint: String(localized: "What was said?"), height: 134)
            if canMatch {
                Toggle(String(localized: "Use this turn to match the selected speaker in this meeting"), isOn: $matchVoice)
                    .toggleStyle(.checkbox)
            }
            Text(speaker == Self.shortCode
                 ? String(localized: "Editing the text keeps this turn under Short turns. Choose a speaker above to confirm who spoke.")
                 : String(localized: "Changing the speaker will also update tasks assigned from this line. Regenerate the summary to revise its wording."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        guard app.meeting(note.id) == note, !app.screenLocked, app.busy[note.id] == nil else { return }
        app.change(note.id) { note in
            guard let index = note.utterances.firstIndex(where: { $0.id == phrase.id }) else { return }
            if speaker == Self.shortCode {
                note.utterances[index].shortAttribution = .unassigned
                note.utterances[index].reviewedSpeaker = nil
            } else if speaker != phrase.speaker || wasShort {
                let id = speaker.isEmpty ? note.addSpeaker(name: String(newName.prefix(120))) : speaker
                note.reassign(phrase.id, to: id)
            }
            note.utterances[index].text = text.trimmed
            note.utterances[index].edited = true
            note.voiceChecks?.removeAll { $0.id == phrase.id }
        }
        if speaker != (wasShort ? Self.shortCode : phrase.speaker) {
            if !(canMatch && matchVoice) { app.retireLearning(in: note.id, lines: [phrase.id]) }
            app.vectors[note.id]?[phrase.speaker] = nil
            app.vectors[note.id]?[speaker] = nil
        }
        if canMatch, let saved = app.meeting(note.id)?.utterances.first(where: { $0.id == phrase.id }) {
            if matchVoice || note.meetingVoiceSamples?.contains(phrase.id) == true {
                app.selectMeetingVoices(note.id, samples: matchVoice ? [phrase.id] : [],
                    replacing: [phrase.id], targets: matchVoice ? [saved.speaker] : [])
            }
        }
        app.sheet = nil
    }
}
