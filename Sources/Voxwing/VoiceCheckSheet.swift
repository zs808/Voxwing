import FinchEngine
import SwiftUI

extension Meeting {
    // A previous review may predate the stricter rule for acknowledgements.
    // Retain its history, but don't surface a weak speaker for an unknown turn.
    func pendingVoiceChecks(excluding shorts: Set<UUID>? = nil) -> [VoiceCheck] {
        guard let voiceChecks, !voiceChecks.isEmpty else { return [] }
        let hidden = shorts ?? shortTurnIDs
        return voiceChecks.filter { !hidden.contains($0.id) }
    }

    mutating func decide(_ check: VoiceCheck, use person: KnownVoice?, ambiguous: Bool = false) {
        guard voiceChecks?.contains(check) == true else { return }
        if let person {
            guard person.id == check.contact, !person.name.trimmed.isEmpty,
                  let line = utterances.first(where: { $0.id == check.id }),
                  line.speaker == check.speaker, !line.edited, speaker(line.speaker)?.isNoise == false else { return }
            let matches = speakers.filter {
                guard $0.isIndividual else { return false }
                if let id = $0.confirmedVoiceID { return id == person.id }
                return !ambiguous && $0.name == person.name
            }
            let destination: String
            if matches.count == 1 {
                destination = matches[0].id
            } else {
                destination = addSpeaker(name: ambiguous ? person.displayName : person.name)
                speakers[speakers.count - 1].confirmedVoiceID = person.id
            }
            reassign(check.id, to: destination)
        } else {
            if let i = utterances.firstIndex(where: { $0.id == check.id && $0.speaker == check.speaker }) {
                utterances[i].reviewedSpeaker = check.speaker
            }
            voiceChecks?.removeAll { $0.id == check.id }
        }
        if voiceChecks?.isEmpty == true { voiceChecks = nil }
    }
}

struct VoiceCheckSheet: View {
    let app: Workspace
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var player = Playback()
    @State private var active: UUID?
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(String(localized: "Review speaker changes"), systemImage: "person.wave.2").font(.title2.bold())
            Hint(String(localized: "Both models disagree with the group. Scores show similarity. Only the chosen turn changes."))
            if let note = app.meeting(id), !app.screenLocked {
                let people = note.matchingContacts(app.knownVoices)
                let pending = note.pendingVoiceChecks().reduce(into: [UUID: VoiceCheck]()) { $0[$1.id] = $1 }
                let lines = note.utterances.filter { pending[$0.id] != nil }
                SheetList(horizontal: 14) {
                    ForEach(lines) { line in
                        if let check = pending[line.id] {
                            VStack(alignment: .leading, spacing: 0) {
                                row(note, line, check, people.first(where: { $0.id == check.contact }))
                                Divider()
                            }
                        }
                    }
                }.background(.background.secondary, in: .rect(cornerRadius: 12))
                    .disabled(app.busy[id] != nil)
            }
            HStack {
                if !error.isEmpty { Text(error).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.frame(width: 548, height: 420).padding(22)
            .onDisappear { stop() }
            .onChange(of: app.screenLocked) { if app.screenLocked { dismiss() } }
            .onChange(of: app.meeting(id)?.voiceChecks) { if app.meeting(id)?.pendingVoiceChecks().isEmpty != false { dismiss() } }
    }

    private func row(_ note: Meeting, _ line: Utterance, _ check: VoiceCheck, _ person: KnownVoice?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(ClockText.time(line.start)).monospacedDigit().foregroundStyle(.secondary)
                Text(note.label(line.speaker)).lineLimit(1)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Text(person?.displayName ?? String(localized: "Contact unavailable")).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text(verbatim: String(format: "CAM++ %.2f · ERes2NetV2 %.2f", check.primary, check.verifier))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                let playing = active == line.id && player.playing
                Button(playing ? String(localized: "Stop") : String(localized: "Listen to turn"), systemImage: "play.circle") {
                    stop()
                    if !playing { play(note, line.track, line.start, line.end - line.start, line.id, app.preferences.workflow.voicesEnhanced) }
                }.buttonStyle(.link)
                if let person {
                    let clip = person.evidence?.sorted(by: { $0.key < $1.key }).map(\.value)
                        .first { app.meeting($0.source)?.tracks.contains($0.track) == true }
                    let listening = app.referencePlayer.contactID == person.id || (active == person.id && player.playing)
                    if person.referenceMP3 == nil && clip == nil {
                        Text(String(localized: "No reference recording")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button(listening ? String(localized: "Stop") : String(localized: "Reference voice"), systemImage: "waveform") {
                            stop()
                            guard !listening else { return }
                            if person.referenceMP3 != nil {
                                do { try app.referencePlayer.toggle(person) } catch { self.error = error.localizedDescription }
                            } else if let clip, let source = app.meeting(clip.source) {
                                play(source, clip.track, clip.start, clip.seconds, person.id, clip.enhanced)
                            }
                        }.buttonStyle(.link)
                    }
                }
                Spacer()
                Button(String(localized: "Keep")) { decide(check, nil) }.buttonStyle(.bordered)
                Button(String(localized: "Change this turn")) { decide(check, person) }
                    .buttonStyle(.bordered)
                    .disabled(person == nil || line.edited || line.speaker != check.speaker)
            }
        }.padding(.vertical, 13)
    }

    private func decide(_ check: VoiceCheck, _ person: KnownVoice?) {
        guard !app.screenLocked, app.busy[id] == nil, let note = app.meeting(id),
              person.map({ note.matchingContacts(app.knownVoices).contains($0) }) ?? true else { return }
        stop()
        let ambiguous = app.knownVoices.count { $0.name == person?.name } > 1
        app.change(id) { $0.decide(check, use: person, ambiguous: ambiguous) }
        if person != nil {
            app.vectors[id] = nil
            app.answers[id] = nil
            app.answers[app.libraryChat] = nil
            app.retireLearning(in: id, lines: [check.id])
        }
    }

    private func stop() {
        player.close()
        app.referencePlayer.stop()
        active = nil
        error = ""
    }

    private func play(_ note: Meeting, _ track: AudioTrack, _ start: Double, _ duration: Double, _ line: UUID, _ enhanced: Bool) {
        guard let vault = app.vault, !app.screenLocked else { return }
        app.player.pause()
        var copy = note
        copy.tracks = [track]
        do {
            try player.load(copy, from: vault, preferEnhanced: enhanced)
            player.play(from: start, for: duration)
            active = line
        } catch { self.error = error.localizedDescription }
    }
}
