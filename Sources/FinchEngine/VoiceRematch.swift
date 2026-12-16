import Foundation

extension TranscriptDraft {
    /// Reuse suggestions only on the same phrases. An ambiguous cluster cannot prove an identity.
    mutating func reconcileSuggestions(from note: Meeting) {
        guard note.speakers.contains(where: { $0.voiceSuggestion == true }) else { return }
        let prior = Dictionary(uniqueKeysWithValues: note.speakers.map { ($0.id, $0) })
        let grouped = Dictionary(grouping: note.utterances, by: \.track)
        var lookup: [AudioTrack: [Double: Speaker]] = [:]
        for (track, rows) in grouped {
            for (start, candidates) in Dictionary(grouping: rows, by: \.start) {
                guard candidates.count == 1, let row = candidates.first, !row.overlap else { continue }
                lookup[track, default: [:]][start] = prior[row.speaker]
            }
        }
        var revised = speakers
        let lines = Dictionary(grouping: utterances, by: \.speaker)
        for i in revised.indices where revised[i].needsName {
            let rows = lines[revised[i].id] ?? []
            let matches = rows.compactMap { lookup[$0.track]?[$0.start] }.filter { $0.voiceSuggestion == true }
            guard let first = matches.first else { continue }
            let ids = Set(matches.map(\.id))
            if ids.count > 1 || (revised[i].voiceSuggestion == true && revised[i].suggestedName != first.suggestedName) {
                revised[i].suggestedName = nil
                revised[i].suggestionReason = nil
                revised[i].voiceSuggestion = nil
            } else if revised[i].voiceSuggestion != true && matches.count == rows.count {
                revised[i].suggestedName = first.suggestedName
                revised[i].suggestionReason = first.suggestionReason
                revised[i].voiceSuggestion = true
            }
        }
        self = TranscriptDraft(speakers: revised, utterances: utterances, enrollmentVectors: enrollmentVectors,
                               wordTracks: wordTracks, warnings: warnings)
    }
}

extension FileTranscriber {
    /// Only replace voice suggestions. Keep the original turn IDs, manual edits and recap citations.
    public func rematch(_ note: Meeting, vault: NotebookVault, contacts: [KnownVoice], enhanced: Bool = false) async throws
        -> (speakers: [Speaker], count: Int) {
        var speakers = note.speakers
        let phrases = Dictionary(grouping: note.utterances.filter { !$0.overlap }, by: \.speaker)
        var count = 0
        for track in note.tracks where !(track == .microphone && note.origin == .call) {
            try Task.checkCancellation()
            let indices = speakers.indices.filter { index in
                guard speakers[index].needsName, let lines = phrases[speakers[index].id] else { return false }
                return lines.allSatisfy { $0.track == track }
            }
            guard !indices.isEmpty else { continue }
            let analysis = try await voices.diarize(vault.audio(track, for: note.id, enhanced: enhanced), profiles: contacts.voiceProfiles)
            for index in indices {
                let selected = (phrases[speakers[index].id] ?? []).map { VoiceText(start: $0.start, end: $0.end, text: "") }
                if speakers[index].voiceSuggestion == true {
                    speakers[index].suggestedName = nil
                    speakers[index].suggestionReason = nil
                    speakers[index].voiceSuggestion = nil
                }
                guard let voice = analysis.speakerForEnrollment(in: selected),
                      let person = contacts.first(where: { $0.id == voice.profileID }) else { continue }
                speakers[index].suggestVoice(person, similarity: voice.similarity)
                count += 1
            }
        }
        return (speakers, count)
    }
}
