import Foundation

extension Meeting {
    /// The first recording's origin doesn't describe every piece in a join.
    func canCompareVoice(_ line: Utterance) -> Bool {
        guard meetingVoiceSamples?.contains(line.id) != true else { return false }
        guard line.track == .microphone else { return true }
        guard let edit = recordingEdit else { return origin != .call }
        guard let piece = edit.pieces.first(where: { $0.start <= line.start && line.start < $0.end }),
              line.end <= piece.end + 0.001 else { return false }
        return (piece.origin ?? origin) != .call
    }

    var comparisonTracks: [AudioTrack] {
        let shorts = unconfirmedBriefVoiceIDs
        let candidates = Set(speakers.filter(\.canAlignByVoice).map(\.id))
        let labels = Dictionary(grouping: utterances, by: \.speaker)
        return tracks.filter { track in
            labels.count { id, turns in
                candidates.contains(id) && turns.contains { !shorts.contains($0.id) } &&
                    turns.allSatisfy { !$0.edited && $0.track == track && canCompareVoice($0) }
            } > 1
        }
    }
}

extension FileTranscriber {
    /// Reuse a saved transcript. The only inference is on-device diarization.
    public func alignRecording(_ note: Meeting, vault: NotebookVault, speakerLimit: Int? = nil,
                               enhanced: Bool = false, contacts: [KnownVoice] = []) async throws -> [String: String] {
        var merges: [String: String] = [:]
        let profiles = note.matchingContacts(contacts).enrolledProfiles
        for track in note.comparisonTracks {
            try Task.checkCancellation()
            let rendered = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhanced)
            defer { rendered.cleanUp() }
            let analysis = try await voices.diarize(rendered.url, speakerLimit: speakerLimit)
            merges.merge(Self.merges(in: note, track: track, analysis: analysis, profiles: profiles)) { first, _ in first }
        }
        return merges
    }

    static func merges(in note: Meeting, track: AudioTrack, analysis: VoiceAnalysis,
                       profiles: [VoiceProfile] = []) -> [String: String] {
        let groups = Dictionary(grouping: note.utterances, by: \.speaker)
        let shorts = note.unconfirmedBriefVoiceIDs
        var rows: [VoiceLine] = []
        var people: [Int: String] = [:]
        for (index, speaker) in note.speakers.enumerated() {
            guard speaker.canAlignByVoice, let phrases = groups[speaker.id],
                  phrases.allSatisfy({ !$0.edited && $0.track == track && note.canCompareVoice($0) }) else { continue }
            people[index] = speaker.id
            rows += phrases.filter { !shorts.contains($0.id) }.map {
                VoiceLine(start: $0.start, end: $0.end, text: "", speakerID: index,
                          overlap: $0.overlap, modelClip: $0.modelClip)
            }
        }
        let links = analysis.speakerLinks(rows, profiles: profiles)
        var merges: [String: String] = [:]
        for candidates in Dictionary(grouping: links.keys, by: { links[$0] }).values where candidates.count > 1 {
            let ids = candidates.sorted().compactMap { people[$0] }
            // Legacy transcripts have no clip metadata. Never join speakers
            // whose turns interleave. Conflicts only exclude the affected IDs.
            let spans = ids.compactMap { id -> (Double, Double, String)? in
                guard let phrases = groups[id], let start = phrases.map(\.start).min(), let end = phrases.map(\.end).max()
                else { return nil }
                return (start, end, id)
            }.sorted { $0.0 < $1.0 }
            var end = 0.0
            var clean: [String] = []
            for (index, span) in spans.enumerated() {
                let next = index + 1 < spans.count ? spans[index + 1].0 : Double.infinity
                if span.0 >= end && span.1 <= next { clean.append(span.2) }
                end = max(end, span.1)
            }
            guard let target = clean.first else { continue }
            for source in clean.dropFirst() { merges[source] = target }
        }
        return merges
    }
}
