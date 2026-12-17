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

    public static func candidates(in note: Meeting, limit: Int = 6) -> [String: [EnrollmentClip]] {
        let valid = Set(note.speakers.filter { !$0.isNoise }.map(\.id))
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
                while index < rows.count, !first.overlap, !rows[index].overlap,
                      rows[index].speaker == first.speaker, rows[index].start >= end,
                      rows[index].start - end <= 0.35, rows[index].end - first.start <= 10 {
                    end = rows[index].end
                    index += 1
                }
                let start = max(first.start, previousEnd)
                previousEnd = max(previousEnd, end)
                guard valid.contains(first.speaker), !first.overlap else { continue }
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

extension FileTranscriber {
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
