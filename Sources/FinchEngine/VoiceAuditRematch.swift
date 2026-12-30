import Foundation

extension VoiceAudit {
    struct Reference {
        let speaker: String
        let track: AudioTrack
        let range: Range<Double>
        let negative: Bool
    }

    /// Only explicit choices from this meeting can supply identities. An A
    /// or C card shown by the audit is not a confirmation of that example.
    func references(in note: Meeting, choices: [String: [Utterance]]) -> [Reference] {
        let people = Set(note.speakers.filter { $0.isIndividual && !$0.isMe }.map(\.id))
        let selected = (note.meetingVoiceSamples ?? []).union(note.confirmedVoiceExamples ?? [])
        let fallback = Dictionary(choices.values.joined().filter { selected.contains($0.id) }.map { ($0.id, $0) },
                                  uniquingKeysWith: { a, _ in a })
        return note.utterances.compactMap { line in
            guard people.contains(line.speaker), !line.overlap, !rejected.contains(line.id),
                  line.start.isFinite, line.end.isFinite else { return nil }
            let negative = line.voiceIssue == .different
            guard negative || line.voiceIssue == nil else { return nil }
            let range: Range<Double>
            if let excerpt = line.reviewExcerpt, negative || line.reviewedSpeaker == line.speaker {
                let start = line.start + excerpt.lowerBound
                let end = line.start + excerpt.upperBound
                guard start >= line.start, end <= line.end + 0.0001, end > start else { return nil }
                range = start..<min(line.end, end)
            } else if !negative, let chosen = fallback[line.id] {
                range = solo[line.id] ?? chosen.start..<chosen.end
            } else { return nil }
            guard range.upperBound - range.lowerBound >= 1.5 else { return nil }
            return Reference(speaker: line.speaker, track: line.track, range: range, negative: negative)
        }
    }

    /// The manual batch is already on disk. Compute all automatic changes on
    /// a copy, then let the workspace commit once if that version is current.
    func rematch(_ note: Meeting, choices: [String: [Utterance]], directory: [KnownVoice],
                 timelines: [UUID: RecordingEdit],
                 extract: (AudioTrack, Range<Double>) throws -> MeetingVoiceIndex.Pair?,
                 progress: NotebookIntelligence.Progress) async throws -> VoiceRegrouping {
        typealias Index = MeetingVoiceIndex
        let locked = VoiceRegrouping.protectedLines(note, directory: directory, timelines: timelines)
        var bank: [String: [Index.Pair]] = [:]
        var negatives: [String: [Index.Pair]] = [:]
        for ref in references(in: note, choices: choices) {
            try Task.checkCancellation()
            guard let sample = try extract(ref.track, ref.range) else { throw Index.Failure.invalidSample }
            if ref.negative { negatives[ref.speaker, default: []].append(sample) }
            else { bank[ref.speaker, default: []].append(sample) }
        }
        var uncertain = Set(conflicts.map(\.id)).subtracting(locked)
        for line in note.utterances where line.voiceIssue != nil { uncertain.insert(line.id) }
        let mixed = note.mixedIDs
        let probes = note.tracks.flatMap { TurnReview.probes(note, track: $0) }.filter {
            $0.length >= 0.8 && !locked.contains($0.line.id) && !mixed.contains($0.line.speaker)
                && !rejected.contains($0.line.id)
        }
        var targets: [UUID: String] = [:]
        var checked = 0
        if !bank.isEmpty || !negatives.isEmpty {
            for (i, probe) in probes.enumerated() {
                try Task.checkCancellation()
                if i % 32 == 0 || i+1 == probes.count {
                    await progress(String(format: String(localized: "Rematching this meeting · %@/%@"),
                                          (i+1).formatted(), probes.count.formatted()))
                }
                let line = probe.line
                let range = solo[line.id] ?? probe.range
                guard let feature = try extract(line.track, range) else { continue }
                checked += 1
                let result = Index.decision(feature, bank: bank, duration: range.upperBound - range.lowerBound,
                                            shortTurn: line.requiresStrongVoiceMatch, current: line.speaker,
                                            negatives: negatives)
                if let winner = result.winner {
                    targets[line.id] = winner
                    uncertain.remove(line.id)
                } else if result.suspect {
                    uncertain.insert(line.id)
                }
            }
        }
        try Task.checkCancellation()
        var updated = note
        updated.applyAuditRematch(targets, protected: locked, checked: checked, uncertain: uncertain)
        return VoiceRegrouping(meeting: updated, changed: updated.auditRematch?.changed.count ?? 0,
                               protectedCount: locked.count, matched: targets.count)
    }
}
