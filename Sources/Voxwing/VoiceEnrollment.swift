import FinchEngine
import SwiftUI

struct EnrollmentRow: Identifiable, Sendable {
    let speaker: Speaker
    var id: String { speaker.id }
    var clips: [EnrollmentClip]
    var selected: Set<UUID>
    var contact: UUID?
    var chosen: [EnrollmentClip] { clips.filter { selected.contains($0.id) } }

    static func rows(_ note: Meeting, contacts: [KnownVoice], select: Bool = true) -> [Self] {
        let candidates = EnrollmentClip.candidates(in: note, limit: 10)
        let people = Dictionary(grouping: contacts, by: \.name)
        return note.speakers.compactMap { speaker in
            guard !speaker.isNoise, !speaker.name.trimmed.isEmpty else { return nil }
            let clips = candidates[speaker.id] ?? []
            let matches = people[speaker.name] ?? []
            return Self(speaker: speaker, clips: clips, selected: select ? Set(clips.prefix(3).map(\.id)) : [],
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
        var records: [KnownVoice.Evidence?] = []
        var referenceIndex: Int?
    }
    var entries: [Entry] = []

    @concurrent static func prepare(_ rows: [EnrollmentRow], note: Meeting, voices: VoiceEngine, vault: NotebookVault,
                                    enhanced: Bool, saveReference: Bool, dual: Bool = false,
                                    existingReferences: Set<UUID> = [],
                                    ratings: [UUID: VoiceQuality.Rank] = [:]) async throws -> Self {
        let selected = rows.filter { !$0.selected.isEmpty }
        let samples = try await FileTranscriber(voices: voices).samples(
            for: note, vault: vault, excerpts: selected.flatMap(\.chosen), enhanced: enhanced)
        let grouped = Dictionary(grouping: samples, by: { $0.excerpt.speaker })
        let evidence = try await EnrollmentClip.evidence(samples.map(\.excerpt), note: note, vault: vault,
                                                         enhanced: enhanced, dual: dual, ratings: ratings)
        var result = Self()
        for row in selected {
            try Task.checkCancellation()
            let matches = grouped[row.id] ?? []
            guard let accepted = VoiceMatcher.consensus(matches.map(\.vector)) else { continue }
            let samples = accepted.indices.map { matches[$0] }
            var reference: Data?
            var referenceIndex: Int?
            if saveReference && !note.localOnly && !existingReferences.contains(where: { $0 == row.contact }) {
                for (index, sample) in samples.enumerated() {
                    let clip = sample.excerpt
                    reference = try? AudioFiles.reference(note, track: clip.track, vault: vault, enhanced: enhanced,
                                                               start: clip.range.lowerBound, duration: clip.duration)
                    if reference != nil { referenceIndex = index; break }
                }
            }
            result.entries.append(Entry(name: row.speaker.name, contact: row.contact,
                                        vectors: samples.map(\.vector), reference: reference,
                                        records: samples.map { evidence[$0.excerpt.id] }, referenceIndex: referenceIndex))
        }
        return result
    }
}

extension Array where Element == KnownVoice {
    /// A reviewed clip can belong to only one person. Allow an old vector to gain
    /// its missing provenance when its owner explicitly confirms it again.
    mutating func registerSample(_ vector: [Float], evidence: KnownVoice.Evidence?, reference: Data?,
                                 owner: UUID?, name: String, department: String? = nil) -> UUID? {
        guard !vector.isEmpty else { return nil }
        let target = firstIndex { $0.id == owner }
        guard owner == nil || target != nil else { return nil }
        for person in self where person.id != owner {
            if person.samples.contains(vector) { return nil }
            if let evidence, person.evidence?.values.contains(where: {
                $0.source == evidence.source && $0.line == evidence.line
            }) == true { return nil }
        }
        let index: Int
        let position: Int
        if let target {
            index = target
            let bySource = evidence.flatMap { item in
                self[index].evidence?.first { $0.value.source == item.source && $0.value.line == item.line }?.key
            }
            if let old = bySource ?? self[index].samples.firstIndex(of: vector) {
                if let previous = self[index].evidence?[old] {
                    guard let evidence, bySource == old, previous.start == evidence.start,
                          previous.track == evidence.track, previous.seconds == evidence.seconds,
                          previous.enhanced == evidence.enhanced else { return nil }
                }
                if bySource == old, let reference, self[index].referenceMP3 == nil {
                    self[index].referenceMP3 = reference
                    self[index].referenceSample = old
                    if let evidence, evidence.ready, self[index].evidence?[old]?.ready != true {
                        self[index].attach(evidence, at: old)
                    }
                    return self[index].id
                }
                guard let evidence, self[index].evidence?[old] == nil ||
                      (bySource == old && self[index].evidence?[old]?.ready == false && evidence.ready)
                else { return nil }
                position = old
            } else {
                position = self[index].samples.count
                self[index].appendSample(vector)
            }
        } else {
            var person = KnownVoice(name: name, vector: vector)
            person.department = department
            index = count
            position = 0
            append(person)
        }
        if let evidence { self[index].attach(evidence, at: position) }
        if let reference {
            self[index].referenceMP3 = reference
            self[index].referenceSample = position
        }
        return self[index].id
    }
}

extension Workspace {
    /// Commit once, without touching the transcript or its undo history.
    func storeEnrollment(_ batch: EnrollmentBatch, source: Meeting) throws -> Int {
        guard !screenLocked, let vault, !voiceStorageError, let current = meeting(source.id),
              current.speakers == source.speakers, current.utterances == source.utterances,
              current.tracks == source.tracks, current.localOnly == source.localOnly,
              current.recordingEdit == source.recordingEdit else { throw WorkflowError.edited }
        var updated = knownVoices
        var count = 0
        for entry in batch.entries {
            var owner = entry.contact
            if let owner, !updated.contains(where: { $0.id == owner }) { throw WorkflowError.edited }
            var added = false
            for (offset, vector) in entry.vectors.enumerated() {
                let item = entry.records.indices.contains(offset) ? entry.records[offset] : nil
                let hasReference = updated.contains { $0.id == owner && $0.referenceMP3 != nil }
                let reference = !hasReference && allowsReference(from: current) && entry.referenceIndex == offset ? entry.reference : nil
                if let id = updated.registerSample(vector, evidence: item, reference: reference, owner: owner, name: entry.name) {
                    owner = id
                    added = true
                }
            }
            if added { count += 1 }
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
    @State private var reference = true
    @State private var ranking = true
    @State private var ranks: [UUID: VoiceQuality.Rank] = [:]
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    init(app: Workspace, note: Meeting) {
        self.app = app
        self.note = note
        let choices = EnrollmentRow.rows(note, contacts: app.knownVoices, select: false)
        _rows = State(initialValue: choices)
        _expanded = State(initialValue: choices.first(where: { !$0.clips.isEmpty })?.id)
    }

    private var selected: Int { rows.count { !$0.selected.isEmpty } }

    var body: some View {
        EditorSheet(title: String(localized: "Add voices from meeting"), icon: "person.wave.2",
                    action: String(format: String(localized: "Save voices (%@)"), selected.formatted()),
                    enabled: selected > 0 && task == nil && !ranking && app.installed.contains(.speakers) && !app.voiceStorageError,
                    width: 545, commit: save) {
            VStack(alignment: .leading, spacing: 6) {
                Text(note.title).font(.headline).lineLimit(1)
                Hint(String(localized: "Best clips first. Listen and select only the voices you recognize."))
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
            } else if app.allowsReference(from: note) && AudioCompression.lame != nil {
                Toggle(String(localized: "Save missing voice references (up to 6 seconds each)"), isOn: $reference)
                    .toggleStyle(.checkbox).disabled(task != nil)
            }
            if ranking {
                HStack { ProgressView().controlSize(.small); Text(String(localized: "Ranking solo speech…")) }
            } else if task != nil {
                HStack { ProgressView().controlSize(.small); Text(String(localized: "Checking saved audio on this Mac…")) }
            } else if let error {
                Text(error).font(.callout).foregroundStyle(.orange)
            } else {
                Hint(String(localized: "Saved locally. Nothing is sent until you select voice references for a recording."))
            }
        }
        .task(id: rows.map(\.contact)) { await rank() }
        .onDisappear { task?.cancel(); preview.close() }
    }

    private func rank() async {
        guard let vault = app.vault else { ranking = false; return }
        ranking = true
        defer { if !Task.isCancelled { ranking = false } }
        do {
            let targets = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.contact.map { (row.id, $0) } })
            let scores = try await EnrollmentClip.rank(rows.flatMap(\.clips), note: note, contacts: app.knownVoices,
                targets: targets, vault: vault, enhanced: app.preferences.workflow.voicesEnhanced,
                dual: app.installed.contains(.turnReview))
            guard !Task.isCancelled else { return }
            ranks = scores
            for i in rows.indices {
                rows[i].clips.sort { (scores[$0.id]?.score ?? -1) > (scores[$1.id]?.score ?? -1) }
            }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func person(_ row: Binding<EnrollmentRow>) -> some View {
        let item = row.wrappedValue
        let open = expanded == item.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { expanded = open ? nil : item.id } label: {
                    Label(item.speaker.name, systemImage: item.selected.isEmpty ? "person.wave.2" : "checkmark.circle.fill")
                        .lineLimit(1)
                }.buttonStyle(.plain).disabled(item.clips.isEmpty)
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
                        if let rank = ranks[clip.id] {
                            Text("\(rank.score) · \(rank.reason)").font(.caption)
                                .foregroundStyle(rank.issue ? Color.orange : Color.secondary)
                        }
                        Text(clip.text).lineLimit(1).foregroundStyle(.secondary).help(clip.text)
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
                let directory = app.knownVoices
                let existing = Set(directory.filter { $0.referenceMP3 != nil }.map(\.id))
                let include = reference && app.allowsReference(from: note) && AudioCompression.lame != nil
                let batch = try await EnrollmentBatch.prepare(rows, note: note, voices: app.voices, vault: vault,
                    enhanced: app.preferences.workflow.voicesEnhanced, saveReference: include,
                    dual: app.installed.contains(.turnReview), existingReferences: existing, ratings: ranks)
                try Task.checkCancellation()
                guard directory == app.knownVoices else { throw Workspace.WorkflowError.edited }
                guard !batch.entries.isEmpty else {
                    error = String(localized: "No clear samples found. Try another clip.")
                    return
                }
                let count = try app.storeEnrollment(batch, source: note)
                var message = String(format: String(localized: "Saved %@ voices · Skipped %@"), count.formatted(), (selected - count).formatted())
                if include && batch.entries.contains(where: { entry in
                    entry.reference == nil && !existing.contains(where: { $0 == entry.contact })
                }) {
                    message += " · " + String(localized: "Some reference audio could not be saved")
                }
                app.notify(message)
                dismiss()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
