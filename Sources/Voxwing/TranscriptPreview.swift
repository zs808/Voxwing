import FinchEngine
import SwiftUI

/// Kept outside Meeting so a partial response never reaches the vault, exports,
/// search index, or a summary request. Short-lived IDs survive out-of-order inserts.
@MainActor @Observable final class TranscriptPreview {
    struct Key: Hashable {
        let track: AudioTrack
        let index: Int
    }

    struct Row: Identifiable {
        struct ID: Hashable {
            let key: Key
            let position: Int
        }
        let id: ID
        let line: VoiceLine
        let label: String
        let color: Int
    }

    private let call: Bool
    private let names: [String]
    private let labels: Bool
    @ObservationIgnored private var parts: [Key: [Row]] = [:]
    @ObservationIgnored private var finished: Set<Key> = []
    @ObservationIgnored private var attempts: [Key: Int] = [:]
    @ObservationIgnored private var pairSpeakers: [Key: [Int: Int]] = [:]
    private(set) var rows: [Row] = []

    init(call: Bool, names: [String], labels: Bool = true) {
        self.labels = labels
        self.call = call
        self.names = names
    }

    func accept(_ clip: TranscriptClip) {
        let key = Key(track: clip.track, index: clip.index)
        let last = attempts[key] ?? 0
        guard !finished.contains(key), clip.attempt >= last,
              clip.attempt > last || clip.isFinal || clip.lines.count > (parts[key]?.count ?? 0) else { return }
        attempts[key] = clip.attempt
        if clip.isFinal { finished.insert(key) }
        let pair = clip.pairStart.map { Key(track: clip.track, index: $0) }
        var speakers: [Int: Int] = pair.flatMap { pairSpeakers[$0] } ?? [:]
        parts[key] = clip.lines.enumerated().map { position, line in
            let speaker = line.speakerID ?? 0
            let label: String
            let color: Int
            if call && clip.track == .microphone {
                label = String(localized: "You")
                color = 0
            } else if !labels {
                label = NSLocalizedString(clip.track.rawValue, comment: "")
                color = 0
            } else if speaker < 0, speaker >= -names.count {
                color = -speaker - 1
                label = names[color] + " ?"
            } else {
                if speakers[speaker] == nil { speakers[speaker] = speakers.count }
                let localIndex = speakers[speaker] ?? 0
                color = names.count + localIndex + (pair?.index ?? clip.index)
                let number = pair.map { "\($0.index + 1)–\($0.index + 2)" } ?? "\(clip.index + 1)"
                label = String(format: String(localized: "Clip %@ · Speaker %@"), number, "\(localIndex + 1)")
            }
            return Row(id: Row.ID(key: key, position: position), line: line, label: label, color: color)
        }
        if let pair, clip.isFinal { pairSpeakers[pair] = speakers }
        rows = parts.values.flatMap { $0 }.sorted {
            if $0.line.start != $1.line.start { return $0.line.start < $1.line.start }
            if $0.id.key.track != $1.id.key.track { return $0.id.key.track.rawValue < $1.id.key.track.rawValue }
            return $0.id.position < $1.id.position
        }
    }
}

extension Workspace {
    func startPreview(_ note: Meeting, names: [String] = [], labels: Bool = true) -> NotebookIntelligence.Preview? {
        let id = note.id
        guard let token = jobIDs[id], !screenLocked, !note.localOnly, jobs[id]?.isCancelled == false else { return nil }
        let preview = TranscriptPreview(call: note.origin == .call, names: names, labels: labels)
        previews[id] = preview
        return { [weak self, weak preview] clip in
            Task { @MainActor in
                guard let self, let preview, self.previews[id] === preview,
                      self.jobIDs[id] == token, self.jobs[id]?.isCancelled == false,
                      !self.screenLocked, self.meeting(id)?.localOnly == false else { return }
                preview.accept(clip)
            }
        }
    }
}

struct TranscriptPreviewView: View {
    let app: Workspace
    let note: Meeting
    let preview: TranscriptPreview

    var body: some View {
        let query = app.findText.trimmed
        let rows = query.isEmpty ? preview.rows : preview.rows.filter {
            $0.line.text.localizedStandardContains(query) || $0.label.localizedStandardContains(query)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if rows.isEmpty {
                    Text(query.isEmpty ? String(localized: "Waiting for the first segment…") : String(localized: "No results"))
                        .foregroundStyle(.secondary).padding(12)
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 9) {
                            let color = Wing.colors[row.color % Wing.colors.count]
                            Text(row.label).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                .foregroundStyle(color).padding(.horizontal, 7).frame(height: 22)
                                .background(color.opacity(0.13), in: .capsule)
                            Button(ClockText.time(row.line.start)) { app.play(note, from: row.line.start) }
                                .buttonStyle(.plain).font(.system(.caption, design: .monospaced))
                                .help(String(localized: "Play from here"))
                            if (row.line.speakerID ?? 0) < 0 || (note.origin == .call && row.id.key.track == .microphone) {
                                Text(String(format: String(localized: "Clip %@"), "\(row.id.key.index + 1)"))
                                    .font(.caption)
                            }
                        }.foregroundStyle(.secondary)
                        Text(row.line.text).font(.system(size: 15)).lineSpacing(4)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }.padding(.vertical, 10).padding(.horizontal, 12)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
