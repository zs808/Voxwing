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
                guard candidates.count == 1, let row = candidates.first, !row.unsuitableVoice else { continue }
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
            let differentContact = revised[i].suggestedVoiceID.map { $0 != first.suggestedVoiceID && first.suggestedVoiceID != nil } ?? false
            if ids.count > 1 || (revised[i].voiceSuggestion == true &&
                (revised[i].suggestedName != first.suggestedName || differentContact)) {
                revised[i].suggestedName = nil
                revised[i].suggestionReason = nil
                revised[i].voiceSuggestion = nil
            } else if revised[i].voiceSuggestion != true && matches.count == rows.count {
                revised[i].suggestedName = first.suggestedName
                revised[i].suggestionReason = first.suggestionReason
                revised[i].voiceSuggestion = true
                revised[i].suggestedVoiceID = first.suggestedVoiceID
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
        let enrolled = roster.enrolledProfiles
        let eligible = speakers.indices.filter {
            speakers[$0].needsName && (!keepingSuggestions || speakers[$0].voiceSuggestion != true)
        }
        guard !eligible.isEmpty else { return (speakers, 0) }
        let probes = VoiceProbe.candidates(in: note, for: Set(eligible.map { speakers[$0].id }))
        var bySpeaker: [String: [[Float]]] = [:]
        var supplemental: [String: [[Float]]] = [:]
        for track in note.tracks {
            let items = probes.filter { $0.track == track }
            guard !items.isEmpty else { continue }
            let rendered = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhanced)
            defer { rendered.cleanUp() }
            let vectors = try await voices.voiceSamples(rendered.url, groups: items.map(\.ranges))
            for (item, vector) in zip(items, vectors) {
                guard let vector else { continue }
                if item.ranges.count == 1 {
                    bySpeaker[item.speaker, default: []].append(vector)
                } else {
                    supplemental[item.speaker, default: []].append(vector)
                }
            }
        }
        var count = 0
        for index in eligible {
            let vectors = bySpeaker[speakers[index].id] ?? []
            if speakers[index].voiceSuggestion == true, !vectors.isEmpty {
                speakers[index].suggestedName = nil
                speakers[index].suggestionReason = nil
                speakers[index].voiceSuggestion = nil
            }
            guard let match = VoiceMatcher.identify(vectors, supplemental: supplemental[speakers[index].id] ?? [],
                                                    enrolled: enrolled, profiles: profiles),
                  let person = roster.first(where: { $0.id == match.id }) else { continue }
            speakers[index].suggestVoice(person, similarity: match.score)
            count += 1
        }
        return (speakers, count)
    }
}
