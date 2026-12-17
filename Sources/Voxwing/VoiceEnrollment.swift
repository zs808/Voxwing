import FinchEngine
import SwiftUI

struct EnrollmentRow: Identifiable, Sendable {
    let speaker: Speaker
    var id: String { speaker.id }
    let clips: [EnrollmentClip]
    var selected: Set<UUID>
    var contact: UUID?
    var chosen: [EnrollmentClip] { clips.filter { selected.contains($0.id) } }

    static func rows(_ note: Meeting, contacts: [KnownVoice]) -> [Self] {
        let candidates = EnrollmentClip.candidates(in: note)
        let people = Dictionary(grouping: contacts, by: \.name)
        return note.speakers.compactMap { speaker in
            guard !speaker.isNoise, !speaker.name.trimmed.isEmpty else { return nil }
            let clips = candidates[speaker.id] ?? []
            let matches = people[speaker.name] ?? []
            return Self(speaker: speaker, clips: clips, selected: Set(clips.prefix(3).map(\.id)),
                        contact: matches.count == 1 ? matches.first?.id : nil)
        }
    }
}

struct EnrollmentBatch: Sendable {
    struct Entry: Sendable {
        let name: String
        let contact: UUID?
        let vectors: [[Float]]
        let reference: Data?
    }
    var entries: [Entry] = []

    @concurrent static func prepare(_ rows: [EnrollmentRow], note: Meeting, voices: VoiceEngine, vault: NotebookVault,
                                    enhanced: Bool, saveReference: Bool) async throws -> Self {
        let selected = rows.filter { !$0.selected.isEmpty }
        let samples = try await FileTranscriber(voices: voices).samples(
            for: note, vault: vault, excerpts: selected.flatMap(\.chosen), enhanced: enhanced)
        let grouped = Dictionary(grouping: samples, by: { $0.excerpt.speaker })
        var result = Self()
        for row in selected {
            try Task.checkCancellation()
            let matches = grouped[row.id] ?? []
            guard let accepted = VoiceMatcher.consensus(matches.map(\.vector)) else { continue }
            let samples = accepted.indices.map { matches[$0] }
            var reference: Data?
            if saveReference && !note.localOnly {
                for sample in samples {
                    let clip = sample.excerpt
                    reference = try? AudioCompression.reference(from: vault.audio(clip.track, for: note.id, enhanced: enhanced),
                                                               start: clip.range.lowerBound, duration: clip.duration)
                    if reference != nil { break }
                }
            }
            result.entries.append(Entry(name: row.speaker.name, contact: row.contact,
                                        vectors: samples.map(\.vector), reference: reference))
        }
        return result
    }
}

extension Workspace {
    /// Commit once, without touching the transcript or its undo history.
    func storeEnrollment(_ batch: EnrollmentBatch, source: Meeting) throws -> Int {
        guard !screenLocked, let vault, !voiceStorageError, let current = meeting(source.id),
              current.speakers == source.speakers, current.utterances == source.utterances,
              current.tracks == source.tracks, current.localOnly == source.localOnly else { throw WorkflowError.edited }
        var updated = knownVoices
        var count = 0
        for entry in batch.entries {
            guard let first = entry.vectors.first else { continue }
            let index: Int
            if let id = entry.contact {
                guard let existing = updated.firstIndex(where: { $0.id == id }) else { throw WorkflowError.edited }
                index = existing
            } else {
                if updated.contains(where: { $0.samples.contains(first) }) { continue }
                index = updated.count
                updated.append(KnownVoice(name: entry.name, vector: first))
            }
            for vector in entry.vectors { updated[index].appendSample(vector) }
            if let reference = entry.reference, !current.localOnly { updated[index].referenceMP3 = reference }
            count += 1
        }
        if updated != knownVoices {
            try vault.saveVoices(updated)
            knownVoices = updated
            preferences.matchVoices = true
        }
        return count
    }
}

struct VoiceEnrollmentSheet: View {
    let app: Workspace
    let note: Meeting
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [EnrollmentRow]
    @State private var expanded: String?
    @State private var playing: UUID?
    @State private var preview = Playback()
    @State private var reference = false
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        _rows = State(initialValue: EnrollmentRow.rows(note, contacts: app.knownVoices))
    }

    private var selected: Int { rows.count { !$0.selected.isEmpty } }

    var body: some View {
        EditorSheet(title: String(localized: "Add voices from meeting"), icon: "person.wave.2",
                    action: String(format: String(localized: "Save voices (%@)"), selected.formatted()),
                    enabled: selected > 0 && task == nil && app.installed.contains(.speakers) && !app.voiceStorageError,
                    width: 545, commit: save) {
            VStack(alignment: .leading, spacing: 6) {
                Text(note.title).font(.headline).lineLimit(1)
                Hint(String(localized: "We picked up to three solo clips per person. Expand a name to listen or change the selection."))
            }
            if rows.isEmpty {
                Hint(String(localized: "Name a speaker in this meeting first."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($rows) { $row in
                            person($row)
                            if row.id != rows.last?.id { Divider() }
                        }
                    }.padding(.horizontal, 12)
                }.frame(height: min(330, CGFloat(rows.count * 52 + (expanded == nil ? 0 : 275))))
                    .background(.background.secondary, in: .rect(cornerRadius: 12))
                    .disabled(task != nil)
            }
            if !app.installed.contains(.speakers) {
                Hint(String(localized: "Install speaker recognition in Settings first."))
            } else if !note.localOnly && AudioCompression.lame != nil {
                Toggle(String(localized: "Keep a short audio sample per person for optional model matching"), isOn: $reference)
                    .toggleStyle(.checkbox).disabled(task != nil)
            }
            if task != nil {
                HStack { ProgressView().controlSize(.small); Text(String(localized: "Checking saved audio on this Mac…")) }
            } else if let error {
                Text(error).font(.callout).foregroundStyle(.orange)
            } else {
                Hint(String(localized: "Saved locally. Nothing is sent until you select voice references for a recording."))
            }
        }
        .onDisappear { task?.cancel(); preview.close() }
    }

    private func person(_ row: Binding<EnrollmentRow>) -> some View {
        let item = row.wrappedValue
        let open = expanded == item.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(item.speaker.name, isOn: Binding(get: { !item.selected.isEmpty }, set: { enabled in
                    row.selected.wrappedValue = enabled ? Set(item.clips.prefix(3).map(\.id)) : []
                })).toggleStyle(.checkbox).disabled(item.clips.isEmpty).lineLimit(1)
                Spacer()
                if item.clips.isEmpty {
                    Text(String(localized: "Needs 3 seconds of solo speech")).font(.callout).foregroundStyle(.secondary)
                } else {
                    Button { expanded = open ? nil : item.id } label: {
                        HStack(spacing: 6) {
                            Text(item.contact == nil ? String(localized: "New contact") : String(localized: "Add samples"))
                            Text(item.selected.count == 1 ? String(localized: "1 clip") :
                                 String(format: String(localized: "%@ clips"), item.selected.count.formatted()))
                            Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption)
                        }
                    }.buttonStyle(.plain).foregroundStyle(.secondary).font(.callout)
                }
            }.frame(minHeight: 31)
            if open {
                if !app.knownVoices.isEmpty {
                    Picker(String(localized: "Save sample to"), selection: row.contact) {
                        Text(String(localized: "New contact")).tag(UUID?.none)
                        ForEach(app.knownVoices) { Text($0.displayName).tag(Optional($0.id)) }
                    }.controlSize(.small)
                }
                ForEach(item.clips) { clip in
                    HStack(spacing: 9) {
                        Toggle(ClockText.time(clip.range.lowerBound), isOn: Binding(get: { item.selected.contains(clip.id) }, set: { enabled in
                            if enabled { row.selected.wrappedValue.insert(clip.id) }
                            else { row.selected.wrappedValue.remove(clip.id) }
                        })).toggleStyle(.checkbox).monospacedDigit()
                        Text(clip.text).lineLimit(1).foregroundStyle(.secondary)
                        Spacer()
                        let active = playing == clip.id && preview.playing
                        Button(active ? String(localized: "Pause") : String(localized: "Listen"),
                               systemImage: active ? "pause.circle.fill" : "play.circle") {
                            if active { preview.pause(); playing = nil }
                            else { listen(clip) }
                        }.buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.tint).font(.title3)
                    }.font(.callout).padding(.leading, 16)
                }
            }
        }.padding(.vertical, 9)
    }

    private func listen(_ clip: EnrollmentClip) {
        guard let vault = app.vault else { return }
        app.player.pause()
        preview.close()
        var source = note
        source.tracks = [clip.track]
        do {
            try preview.load(source, from: vault, preferEnhanced: app.preferences.workflow.voicesEnhanced)
            preview.play(from: clip.range.lowerBound, for: clip.duration)
            playing = clip.id
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard let vault = app.vault, task == nil else { return }
        preview.close()
        playing = nil
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let batch = try await EnrollmentBatch.prepare(rows, note: note, voices: app.voices, vault: vault,
                    enhanced: app.preferences.workflow.voicesEnhanced, saveReference: reference)
                try Task.checkCancellation()
                guard !batch.entries.isEmpty else {
                    error = String(localized: "No clear samples found. Try another clip.")
                    return
                }
                let count = try app.storeEnrollment(batch, source: note)
                var message = String(format: String(localized: "Saved %@ voices · Skipped %@"), count.formatted(), (selected - count).formatted())
                if reference && batch.entries.contains(where: { $0.reference == nil }) {
                    message += " · " + String(localized: "Some reference audio could not be saved")
                }
                app.notify(message)
                dismiss()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
