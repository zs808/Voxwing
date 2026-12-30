import Foundation

/// A per-run selection. The meeting's saved roster, voice library and audio are read-only.
public struct VoiceRegrouping: Sendable {
    public let meeting: Meeting
    public let changed: Int
    public let protectedCount: Int
    public let matched: Int

    public var unnamed: Int {
        let missing = Set(meeting.speakers.filter { $0.needsName && $0.suggestedName?.nonEmpty == nil }.map(\.id))
        let shorts = meeting.shortTurnIDs
        return meeting.utterances.count { missing.contains($0.speaker) && !shorts.contains($0.id) }
    }

    public func markingNoise(_ marks: [String: Int]) -> Self {
        guard !marks.isEmpty else { return self }
        var next = meeting
        for i in next.speakers.indices {
            if let gap = marks[next.speakers[i].id] { next.speakers[i].markBackgroundNoise(gapDB: gap) }
        }
        return Self(meeting: next, changed: changed, protectedCount: protectedCount, matched: matched)
    }

    public enum Failure: LocalizedError {
        case participants, audio
        public var errorDescription: String? {
            switch self {
            case .participants: String(localized: "Choose at least two distinct participants with usable voice samples.")
            case .audio: String(localized: "Some selected voices could not be read. Check their samples and try again.")
            }
        }
    }

    /// A confirmed excerpt can span several adjacent utterances. Also match the
    /// original track timeline when a join or split has changed the row IDs.
    static func protectedLines(_ note: Meeting, directory: [KnownVoice],
                               timelines: [UUID: RecordingEdit] = [:]) -> Set<UUID> {
        let records = directory.flatMap { person in
            Array((person.evidence ?? [:]).values) + (person.corrections ?? []).compactMap(\.evidence)
        }
        var ids = overlappingLines(note, evidence: records, timelines: timelines)
        for contact in directory {
            for correction in contact.corrections ?? [] { ids.formUnion(correction.lines) }
        }
        // A display name or the longest turn alone is not evidence of a
        // human decision about a specific utterance.
        ids.formUnion(note.confirmedVoiceExamples ?? [])
        ids.formUnion(note.meetingVoiceSamples ?? [])
        for line in note.utterances where line.voiceIssue != nil || line.edited || line.reviewedSpeaker == line.speaker {
            ids.insert(line.id)
        }
        return ids
    }

    static func overlappingLines(_ note: Meeting, evidence: [KnownVoice.Evidence],
                                 timelines: [UUID: RecordingEdit]) -> Set<UUID> {
        var ids = Set<UUID>()
        var ranges: [AudioTrack: [Range<Double>]] = [:]
        func original(_ source: UUID, _ track: AudioTrack, _ interval: Range<Double>) {
            if source == note.id {
                ranges[track, default: []].append(interval)
            } else if let edit = note.recordingEdit {
                for piece in edit.pieces where piece.source == source && piece.tracks.contains(track) {
                    let start = max(interval.lowerBound, piece.offset)
                    let stop = min(interval.upperBound, piece.offset + piece.duration)
                    if start < stop {
                        let shift = piece.start - piece.offset
                        ranges[track, default: []].append((start + shift)..<(stop + shift))
                    }
                }
            }
        }
        func protect(_ item: KnownVoice.Evidence) {
            ids.insert(item.line)
            guard item.start.isFinite, item.seconds.isFinite, item.seconds > 0 else { return }
            let end = item.start + item.seconds
            guard let edit = timelines[item.source], item.source != note.id else {
                original(item.source, item.track, item.start..<end)
                return
            }
            // Both the enrollment and this meeting may be different edits of the same original.
            for piece in edit.pieces where piece.tracks.contains(item.track) {
                let start = max(item.start, piece.start)
                let stop = min(end, piece.end)
                if start < stop {
                    let shift = piece.offset - piece.start
                    original(piece.source, item.track, (start + shift)..<(stop + shift))
                }
            }
        }
        for item in evidence { protect(item) }
        for line in note.utterances where ranges[line.track]?.contains(where: {
            $0.lowerBound < line.end && $0.upperBound > line.start
        }) == true {
            ids.insert(line.id)
        }
        return ids
    }

    /// Reuse a named group first. An anonymous group can become a destination
    /// only if every line in it was independently verified for the same person.
    /// Otherwise weak turns would silently inherit a new identity.
    static func apply(to source: Meeting, directory: [KnownVoice], selected: Set<UUID>, verified: [UUID: UUID],
                      protected: Set<UUID>) -> Self {
        let participants = directory.filter { selected.contains($0.id) }
        let roster = Set(participants.map(\.id))
        let people = source.speakers.filter { !$0.isNoise && !$0.isMe }
        let eligible = Set(people.map(\.id))
        let hits = source.utterances.reduce(into: [UUID: UUID]()) { map, line in
            guard eligible.contains(line.speaker), !protected.contains(line.id),
                  !line.edited, !line.overlap, line.reviewedSpeaker != line.speaker,
                  source.confirmedVoiceExamples?.contains(line.id) != true,
                  let id = verified[line.id], roster.contains(id) else { return }
            map[line.id] = id
        }
        let unchanged = Self(meeting: source, changed: 0, protectedCount: protected.count, matched: hits.count)
        guard !hits.isEmpty else { return unchanged }
        var note = source
        note.saveBeforeRegroup()
        let groups = Dictionary(grouping: source.utterances, by: \.speaker)
        let index = VoiceIdentityIndex(directory)
        let labelled = index.confirmedSpeakers(people)
        var destinations: [UUID: String] = [:]
        for person in participants {
            guard let matches = labelled[person.id],
                  matches.count == 1, let speaker = matches.first else { continue }
            destinations[person.id] = speaker.id
        }
        for speaker in people where speaker.canAlignByVoice {
            guard let lines = groups[speaker.id], let first = lines.first, let id = hits[first.id],
                  destinations[id] == nil, lines.allSatisfy({ hits[$0.id] == id }) else { continue }
            destinations[id] = speaker.id
        }
        let used = Set(hits.values)
        for contact in participants where used.contains(contact.id) {
            let destination = destinations[contact.id] ?? note.addSpeaker()
            destinations[contact.id] = destination
            if let i = note.speakers.firstIndex(where: { $0.id == destination }), note.speakers[i].needsName {
                note.speakers[i].suggestVoice(contact, similarity: nil)
                if index.unique(contact.name) == nil { note.speakers[i].suggestedName = contact.displayName }
            }
        }

        return finish(source, prepared: note, targets: hits.compactMapValues { destinations[$0] },
                      protected: protected, directory: directory, used: used, destinations: destinations)
    }

    /// A meeting sample already names its exact destination, even for namesakes.
    static func finish(_ source: Meeting, prepared: Meeting, targets: [UUID: String], protected: Set<UUID>,
                       directory: [KnownVoice] = [], used: Set<UUID> = [], destinations: [UUID: String] = [:],
                       meetingOnly: Bool = false) -> Self {
        var note = prepared
        let index = VoiceIdentityIndex(directory)
        var moves: [UUID: (from: String, to: String)] = [:]
        var confirmed = Set<UUID>()
        var replacements: [String: Set<String>] = [:]
        for i in note.utterances.indices {
            let line = note.utterances[i]
            guard let next = targets[line.id], !protected.contains(line.id) else { continue }
            if line.isShortTurnCandidate && line.shortAttribution != .verified {
                note.utterances[i].shortAttribution = .verified
                if next == line.speaker { confirmed.insert(line.id) }
            }
            guard next != line.speaker else { continue }
            note.utterances[i].speaker = next
            moves[line.id] = (line.speaker, next)
            replacements[line.speaker, default: []].insert(next)
        }
        // A partial reassignment can leave clips behind under the previous
        // speaker ID. They did not pass verification. Do not keep displaying
        // the destination's old name on those residual groups.
        for i in note.speakers.indices {
            let speaker = note.speakers[i]
            guard replacements[speaker.id] != nil, speaker.needsName, speaker.voiceSuggestion == true else { continue }
            if !meetingOnly {
                guard let contact = index.suggested(speaker), used.contains(contact.id),
                      destinations[contact.id] != speaker.id else { continue }
            }
            note.speakers[i].suggestedName = nil
            note.speakers[i].suggestionReason = nil
            note.speakers[i].voiceSuggestion = nil
        }
        guard !moves.isEmpty || !confirmed.isEmpty else {
            // A label-only refresh must not consume the previous undo copy.
            var updated = source
            updated.speakers = note.speakers
            return Self(meeting: updated, changed: 0, protectedCount: protected.count, matched: targets.count)
        }
        let remaining = Set(note.utterances.map(\.speaker))
        let emptied = replacements.filter { !remaining.contains($0.key) }
        // Keep citations and owners consistent without regenerating either recap.
        // A split with several possible owners must not credit a random person.
        func repair(_ recap: inout Recap) {
            for i in recap.items.indices {
                guard let citation = recap.items[i].citation, let move = moves[citation] else { continue }
                if recap.items[i].owner == move.from { recap.items[i].owner = move.to }
            }
            for (from, targets) in emptied {
                let single = targets.count == 1 ? targets.first : nil
                let old = "[[\(from)]]"
                let replacement = single.map { "[[\($0)]]" } ?? source.label(from)
                recap.overview = recap.overview.replacingOccurrences(of: old, with: replacement)
                for i in recap.items.indices {
                    if recap.items[i].owner == from { recap.items[i].owner = single }
                    recap.items[i].body = recap.items[i].body.replacingOccurrences(of: old, with: replacement)
                }
            }
        }
        repair(&note.recap)
        if var previous = note.previousRecap { repair(&previous); note.previousRecap = previous }
        note.speakers.removeAll { emptied[$0.id] != nil }
        let affected = Set(replacements.keys).union(moves.values.map(\.to))
        note.voiceChecks?.removeAll { confirmed.contains($0.id) || (meetingOnly ? moves[$0.id] != nil : affected.contains($0.speaker)) }
        if note.voiceChecks?.isEmpty == true { note.voiceChecks = nil }
        return Self(meeting: note, changed: moves.count + confirmed.count, protectedCount: protected.count, matched: targets.count)
    }
}
