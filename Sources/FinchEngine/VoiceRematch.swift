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
    public func rematch(_ note: Meeting, vault: NotebookVault, contacts: [KnownVoice], enhanced: Bool = false,
                        keepingSuggestions: Bool = false) async throws -> (speakers: [Speaker], count: Int) {
        var speakers = note.speakers
        let roster = note.matchingContacts(contacts)
        guard !roster.isEmpty else { return (speakers, 0) }
        let profiles = roster.voiceProfiles
        let eligible = speakers.indices.filter {
            speakers[$0].needsName && (!keepingSuggestions || speakers[$0].voiceSuggestion != true)
        }
        guard !eligible.isEmpty else { return (speakers, 0) }
        let choices = EnrollmentClip.candidates(in: note, limit: 3)
        let excerpts = eligible.flatMap { choices[speakers[$0].id] ?? [] }
        let extracted = try await samples(for: note, vault: vault, excerpts: excerpts, enhanced: enhanced)
        let bySpeaker = Dictionary(grouping: extracted, by: { $0.excerpt.speaker })
        var count = 0
        for index in eligible {
            let vectors = bySpeaker[speakers[index].id]?.map(\.vector) ?? []
            guard let match = VoiceMatcher.matchSamples(vectors, profiles: profiles),
                  let person = roster.first(where: { $0.id == match.id }) else { continue }
            speakers[index].suggestVoice(person, similarity: match.score)
            count += 1
        }
        return (speakers, count)
    }
}
