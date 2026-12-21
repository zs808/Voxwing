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
            guard speaker.isIndividual, !speaker.name.trimmed.isEmpty else { return nil }
            let clips = candidates[speaker.id] ?? []
            let matches = people[speaker.name] ?? []
            return Self(speaker: speaker, clips: clips, selected: select ? Set(clips.prefix(3).map(\.id)) : [],
                        contact: matches.count == 1 ? matches.first?.id : nil)
        }
    }
}

// The sheet starts with no confirmed clips. Keep the draft separate from the
// ranked rows so a checkbox never replaces the collection being laid out.
struct EnrollmentDraft {
    var targets: [String: UUID] {
        didSet { if oldValue != targets { ratings = nil } }
    }
    // nil while waiting for this set of contacts, empty if ranking failed.
    private(set) var ratings: [UUID: VoiceQuality.Rank]?
    private var picks: [String: Set<UUID>] = [:]
    var count: Int { picks.count }

    init(_ rows: [EnrollmentRow]) {
        targets = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.contact.map { (row.id, $0) } })
    }

    subscript(_ speaker: String) -> Set<UUID> {
        get { picks[speaker] ?? [] }
        set { picks[speaker] = newValue.isEmpty ? nil : newValue }
    }

    mutating func finishRanking(_ scores: [UUID: VoiceQuality.Rank], for contacts: [String: UUID]) {
        if contacts == targets { ratings = scores }
    }

    func rankedClips(_ row: EnrollmentRow) -> [EnrollmentClip] {
        guard let ratings, !ratings.isEmpty else { return row.clips }
        return row.clips.sorted { (ratings[$0.id]?.score ?? -1) > (ratings[$1.id]?.score ?? -1) }
    }

    func confirmed(_ rows: [EnrollmentRow]) -> [EnrollmentRow] {
        rows.compactMap { row in
            guard let selected = picks[row.id] else { return nil }
            var result = row
            result.clips = rankedClips(row)
            result.selected = selected
            result.contact = targets[row.id]
            return result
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
    // Validate against the same meeting snapshot that supplied the candidates.
    @State private var note: Meeting
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [EnrollmentRow]
    @State private var draft: EnrollmentDraft
    @State private var expanded: String?
    @State private var playing: UUID?
    @State private var preview = Playback()
    @State private var reference = true
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    init(app: Workspace, note: Meeting) {
        self.app = app
        _note = State(initialValue: note)
        let choices = EnrollmentRow.rows(note, contacts: app.knownVoices, select: false)
        _rows = State(initialValue: choices)
        _draft = State(initialValue: EnrollmentDraft(choices))
        _expanded = State(initialValue: choices.first(where: { !$0.clips.isEmpty })?.id)
    }

    private var selected: Int { draft.count }
    private var ranking: Bool { draft.ratings == nil }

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
                EnrollmentList(rows: rows, contacts: app.knownVoices, draft: $draft,
                               expanded: $expanded, playing: preview.playing ? playing : nil, listen: listen)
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
        .task(id: draft.targets) { [targets = draft.targets] in await rank(for: targets) }
        .onDisappear { task?.cancel(); preview.close() }
    }

    private func rank(for targets: [String: UUID]) async {
        guard let vault = app.vault else { draft.finishRanking([:], for: targets); return }
        error = nil
        do {
            let scores = try await EnrollmentClip.rank(rows.flatMap(\.clips), note: note, contacts: app.knownVoices,
                targets: targets, vault: vault, enhanced: app.preferences.workflow.voicesEnhanced,
                dual: app.installed.contains(.turnReview))
            guard !Task.isCancelled else { return }
            draft.finishRanking(scores, for: targets)
        } catch {
            guard !Task.isCancelled, draft.targets == targets else { return }
            draft.finishRanking([:], for: targets)
            self.error = error.localizedDescription
        }
    }
}

struct EnrollmentList: View {
    let rows: [EnrollmentRow]
    let contacts: [KnownVoice]
    @Binding var draft: EnrollmentDraft
    @Binding var expanded: String?
    let playing: UUID?
    let listen: (EnrollmentClip) -> Void

    var body: some View {
        ScrollView {
            // Only one group (at most ten clips) expands. Measure it exactly
            // instead of estimating every header at the expanded height.
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    VStack(spacing: 0) {
                        person(row)
                        if row.id != rows.last?.id { Divider() }
                    }
                }
            }.padding(.horizontal, 12)
        }.frame(height: min(330, CGFloat(rows.count * 52 + (expanded == nil ? 0 : 275))))
            .background(.background.secondary, in: .rect(cornerRadius: 12))
    }

    private func person(_ item: EnrollmentRow) -> some View {
        let count = draft[item.id].count
        let open = expanded == item.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { expanded = open ? nil : item.id } label: {
                    Label(item.speaker.name, systemImage: count == 0 ? "person.wave.2" : "checkmark.circle.fill")
                        .lineLimit(1)
                }.buttonStyle(.plain).disabled(item.clips.isEmpty)
                Spacer()
                if item.clips.isEmpty {
                    Text(String(localized: "Needs 3 seconds of solo speech")).font(.callout).foregroundStyle(.secondary)
                } else {
                    Button { expanded = open ? nil : item.id } label: {
                        HStack(spacing: 6) {
                            Text(draft.targets[item.id] == nil ? String(localized: "New contact") : String(localized: "Add samples"))
                            Text(count == 1 ? String(localized: "1 clip") :
                                 String(format: String(localized: "%@ clips"), count.formatted()))
                            Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption)
                        }
                    }.buttonStyle(.plain).foregroundStyle(.secondary).font(.callout)
                }
            }.frame(minHeight: 31)
            if open {
                if !contacts.isEmpty {
                    Picker(String(localized: "Save sample to"), selection: $draft.targets[item.id]) {
                        Text(String(localized: "New contact")).tag(UUID?.none)
                        ForEach(contacts) { Text($0.displayName).tag(Optional($0.id)) }
                    }.controlSize(.small)
                }
                ForEach(draft.rankedClips(item)) { clip in
                    HStack(spacing: 9) {
                        Toggle(ClockText.time(clip.range.lowerBound), isOn: $draft[item.id][includes: clip.id])
                            .toggleStyle(.checkbox).monospacedDigit().fixedSize()
                        if let rank = draft.ratings?[clip.id] {
                            Text("\(rank.score) · \(rank.reason)").font(.caption)
                                .foregroundStyle(rank.issue ? Color.orange : Color.secondary)
                        }
                        Text(clip.text).lineLimit(1).foregroundStyle(.secondary).help(clip.text)
                        Spacer()
                        let active = playing == clip.id
                        Button(active ? String(localized: "Pause") : String(localized: "Listen"),
                               systemImage: active ? "pause.circle.fill" : "play.circle") {
                            listen(clip)
                        }.buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.tint).font(.title3)
                    }.font(.callout).padding(.leading, 16)
                }
            }
        }.padding(.vertical, 9)
    }
}

extension VoiceEnrollmentSheet {
    private func listen(_ clip: EnrollmentClip) {
        if playing == clip.id && preview.playing {
            preview.pause()
            playing = nil
            return
        }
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
        guard let vault = app.vault, task == nil, let ratings = draft.ratings else { return }
        let confirmed = draft.confirmed(rows)
        guard !confirmed.isEmpty else { return }
        preview.close()
        playing = nil
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let directory = app.knownVoices
                let existing = Set(directory.filter { $0.referenceMP3 != nil }.map(\.id))
                let include = reference && app.allowsReference(from: note) && AudioCompression.lame != nil
                let batch = try await EnrollmentBatch.prepare(confirmed, note: note, voices: app.voices, vault: vault,
                    enhanced: app.preferences.workflow.voicesEnhanced, saveReference: include,
                    dual: app.installed.contains(.turnReview), existingReferences: existing, ratings: ratings)
                try Task.checkCancellation()
                guard directory == app.knownVoices else { throw Workspace.WorkflowError.edited }
                guard !batch.entries.isEmpty else {
                    error = String(localized: "No clear samples found. Try another clip.")
                    return
                }
                let count = try app.storeEnrollment(batch, source: note)
                var message = String(format: String(localized: "Saved %@ voices · Skipped %@"), count.formatted(), (confirmed.count - count).formatted())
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
