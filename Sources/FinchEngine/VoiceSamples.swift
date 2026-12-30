import Foundation

extension Meeting {
    public mutating func suggestParticipants() {
        guard !invitees.isEmpty, !utterances.isEmpty else { return }
        TranscriptAssembly.applyHints(to: &self, invitees: invitees, cues: [])
    }

    public func matchingContacts(_ available: [KnownVoice]) -> [KnownVoice] {
        guard let voiceContactIDs else { return available }
        return available.filter { voiceContactIDs.contains($0.id) }
    }
}

/// Candidate excerpts are derived from the current labels. The original
/// utterances, their timestamps and summary citations always stay intact.
public struct EnrollmentClip: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let speaker: String
    public let track: AudioTrack
    public let range: Range<Double>
    public let text: String
    public var duration: Double { range.upperBound - range.lowerBound }

    public init(id: UUID, speaker: String, track: AudioTrack, range: Range<Double>, text: String) {
        self.id = id
        self.speaker = speaker
        self.track = track
        self.range = range
        self.text = text
    }

    public static func candidates(in note: Meeting, limit: Int = 6) -> [String: [EnrollmentClip]] {
        let valid = Set(note.speakers.filter { $0.isIndividual }.map(\.id))
        let shorts = note.unconfirmedBriefVoiceIDs
        var groups: [String: [EnrollmentClip]] = [:]
        for track in note.tracks {
            let rows = note.utterances.filter { $0.track == track && $0.start >= 0 && $0.end > $0.start }
                .sorted { $0.start < $1.start }
            var previousEnd = 0.0
            var index = 0
            while index < rows.count {
                let first = rows[index]
                var end = first.end
                index += 1
                // Short adjacent turns by the same speaker can form one useful sample.
                while index < rows.count, !shorts.contains(first.id), !shorts.contains(rows[index].id),
                      !first.unsuitableVoice, !rows[index].unsuitableVoice,
                      rows[index].speaker == first.speaker, rows[index].start >= end,
                      rows[index].start - end <= 0.35, rows[index].end - first.start <= 10 {
                    end = rows[index].end
                    index += 1
                }
                let start = max(first.start, previousEnd)
                previousEnd = max(previousEnd, end)
                guard valid.contains(first.speaker), !first.unsuitableVoice, !shorts.contains(first.id) else { continue }
                let stop = min(end, index < rows.count ? rows[index].start : end, start + 10)
                guard stop - start >= 3 else { continue }
                let trim = stop - start >= 3.31 ? 0.15 : 0
                groups[first.speaker, default: []].append(EnrollmentClip(
                    id: first.id, speaker: first.speaker, track: track, range: (start + trim)..<(stop - trim),
                    text: String(first.text.prefix(110))))
            }
        }
        return groups.mapValues { choices in
            let ranked = choices.sorted { $0.duration == $1.duration
                ? $0.range.lowerBound < $1.range.lowerBound : $0.duration > $1.duration }
            var picked: [EnrollmentClip] = []
            for item in ranked {
                if picked.count >= limit { break }
                if picked.allSatisfy({ abs($0.range.lowerBound - item.range.lowerBound) >= 20 }) { picked.append(item) }
            }
            let ids = Set(picked.map(\.id))
            return picked + ranked.filter { !ids.contains($0.id) }.prefix(max(0, limit - picked.count))
        }
    }
}

public struct VoiceSample: Sendable {
    public let excerpt: EnrollmentClip
    public let vector: [Float]
}

/// Keep enrollment and reference audio restricted to individually playable
/// clips. Only local identification may also combine shorter utterances.
public struct VoiceProbe: Sendable {
    public let speaker: String
    public let track: AudioTrack
    public let ranges: [Range<Double>]

    public static func candidates(in note: Meeting, for ids: Set<String>) -> [Self] {
        let regular = EnrollmentClip.candidates(in: note, limit: 3)
        let unassigned = note.unconfirmedBriefVoiceIDs
        let valid = Set(note.speakers.filter { ids.contains($0.id) && $0.isIndividual }.map(\.id))
        var result = valid.sorted().flatMap { id in
            (regular[id] ?? []).map { Self(speaker: id, track: $0.track, ranges: [$0.range]) }
        }
        var counts = regular.mapValues(\.count)
        for track in note.tracks {
            let rows = note.utterances.filter { $0.track == track }.sorted { $0.start < $1.start }
            var short: [String: [Range<Double>]] = [:]
            var previousEnd = 0.0
            for (i, row) in rows.enumerated() {
                defer { previousEnd = max(previousEnd, row.end) }
                guard valid.contains(row.speaker), !row.unsuitableVoice, !unassigned.contains(row.id), let count = counts[row.speaker],
                      count > 0 && count < 3 else { continue }
                let next = i + 1 < rows.count ? rows[i + 1].start : Double.infinity
                let start = max(row.start, previousEnd) + 0.08
                let end = min(row.end, next) - 0.08
                guard end - start >= 0.9, end - start < 2.84 else { continue }
                let range = start..<end
                guard !(regular[row.speaker] ?? []).contains(where: { $0.track == track && $0.range.overlaps(range) }) else { continue }
                short[row.speaker, default: []].append(range)
            }
            for id in short.keys.sorted() {
                let ranked = (short[id] ?? []).sorted { ($0.upperBound - $0.lowerBound) > ($1.upperBound - $1.lowerBound) }
                var pending: [Range<Double>] = []
                var total = 0.0
                for range in ranked {
                    if counts[id, default: 0] >= 3 { break }
                    pending.append(range)
                    total += range.upperBound - range.lowerBound
                    if total >= 7 || range == ranked.last {
                        guard total >= 4 else { break }
                        result.append(Self(speaker: id, track: track, ranges: pending.sorted { $0.lowerBound < $1.lowerBound }))
                        counts[id, default: 0] += 1
                        pending = []
                        total = 0
                    }
                }
            }
        }
        return result
    }
}

extension FileTranscriber {
    /// Learning needs a few clean clips. Seek directly into the underlying
    /// files even if the user joined two hours of room recordings.
    public func correctionSamples(for note: Meeting, speaker: String, vault: NotebookVault,
                                  enhanced: Bool, limit: Int = 3) async throws -> [VoiceSample] {
        let candidates = EnrollmentClip.candidates(in: note, limit: limit)[speaker] ?? []
        var files: [URL: [(EnrollmentClip, Range<Double>)]] = [:]
        for candidate in candidates {
            var range = candidate.range
            var source = note.id
            if let edit = note.recordingEdit {
                guard let piece = edit.pieces.first(where: {
                    $0.tracks.contains(candidate.track) && $0.start <= range.lowerBound && $0.end >= range.upperBound
                }) else { continue }
                source = piece.source
                let start = max(0, range.lowerBound - piece.start + piece.offset)
                range = start..<(start + candidate.duration)
            }
            files[vault.audio(candidate.track, for: source, enhanced: enhanced), default: []].append((candidate, range))
        }
        var samples: [VoiceSample] = []
        for file in files.keys.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let items = files[file] ?? []
            let vectors = try await voices.voiceSamples(file, ranges: items.map { $0.1 })
            for (item, vector) in zip(items, vectors) {
                if let vector { samples.append(VoiceSample(excerpt: item.0, vector: vector)) }
            }
        }
        return samples
    }

    public func samples(for note: Meeting, vault: NotebookVault, excerpts: [EnrollmentClip],
                        enhanced: Bool = false) async throws -> [VoiceSample] {
        var vectors: [UUID: [Float]] = [:]
        for (track, items) in Dictionary(grouping: excerpts, by: \.track) {
            let rendered = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhanced)
            defer { rendered.cleanUp() }
            let file = rendered.url
            let results = try await voices.voiceSamples(file, ranges: items.map(\.range))
            for (item, vector) in zip(items, results) {
                vectors[item.id] = vector
            }
        }
        return excerpts.compactMap { item in
            vectors[item.id].map { VoiceSample(excerpt: item, vector: $0) }
        }
    }
}
