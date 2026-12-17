import Foundation

extension FileTranscriber {
    /// Reuse a saved transcript. The only inference is on-device diarization.
    public func alignRecording(_ note: Meeting, vault: NotebookVault, speakerLimit: Int? = nil,
                               enhanced: Bool = false) async throws -> [String: String] {
        var merges: [String: String] = [:]
        for track in note.tracks where !(track == .microphone && note.origin == .call) {
            try Task.checkCancellation()
            let rendered = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhanced)
            defer { rendered.cleanUp() }
            let analysis = try await voices.diarize(rendered.url, speakerLimit: speakerLimit)
            merges.merge(Self.merges(in: note, track: track, analysis: analysis)) { first, _ in first }
        }
        return merges
    }

    static func merges(in note: Meeting, track: AudioTrack, analysis: VoiceAnalysis) -> [String: String] {
        let groups = Dictionary(grouping: note.utterances, by: \.speaker)
        var rows: [VoiceLine] = []
        var people: [Int: String] = [:]
        for (index, speaker) in note.speakers.enumerated() {
            guard speaker.needsName, speaker.suggestedName == nil, let phrases = groups[speaker.id],
                  phrases.allSatisfy({ !$0.edited && $0.track == track }) else { continue }
            people[index] = speaker.id
            rows += phrases.map {
                VoiceLine(start: $0.start, end: $0.end, text: "", speakerID: index,
                          overlap: $0.overlap, modelClip: $0.modelClip)
            }
        }
        let links = analysis.speakerLinks(rows)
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
