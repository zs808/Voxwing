import Foundation

public struct SplitSuggestion: Codable, Equatable, Sendable {
    public let line: UUID
    public let first: String
    public let second: String
    public let reason: String
    public let automatic: Bool

    public init(line: UUID, first: String, second: String, reason: String, automatic: Bool) {
        self.line = line
        self.first = first
        self.second = second
        self.reason = reason
        self.automatic = automatic
    }
}

/// Each edit has immediate parents for undo, and a flat timeline pointing only at original tracks.
/// A silence is a hole in the timeline. A skipped interruption is still visible as a gap marker.
public struct RecordingEdit: Codable, Equatable, Sendable {
    public struct Piece: Codable, Equatable, Sendable {
        public let source: UUID
        public var start: Double
        public var offset: Double
        public var duration: Double
        public var tracks: [AudioTrack]
        public var gap: Double
        public var needsText: Bool
        public var recordedAt: Date
        /// Older edits inherit the meeting origin. New mixed recordings need
        /// to distinguish room audio from the caller's own microphone.
        public var origin: MeetingOrigin?
        public var end: Double { start + duration }
    }

    public let group: UUID
    public let parents: [UUID]
    public var pieces: [Piece]
    public var undone = false

    public enum Failure: LocalizedError {
        case invalid, inUse
        public var errorDescription: String? {
            switch self {
            case .invalid: String(localized: "Choose playable recordings and a split point inside the recording.")
            case .inUse: String(localized: "This original is used by another recording. Keep it until the edited copies are removed.")
            }
        }
    }

    private static func timeline(_ note: Meeting) throws -> [Piece] {
        guard note.state != .recording, !note.tracks.isEmpty, note.duration.isFinite, note.duration > 0,
              note.duration < 1e9 else { throw Failure.invalid }
        if let edit = note.recordingEdit { return edit.pieces }
        var piece = Piece(source: note.id, start: 0, offset: 0, duration: note.duration,
                          tracks: note.tracks, gap: 0, needsText: note.utterances.isEmpty, recordedAt: note.startedAt,
                          origin: note.origin)
        if let tail = note.interruptedTail {
            piece.duration = tail
            let missing = Piece(source: note.id, start: tail, offset: tail, duration: note.duration - tail,
                                tracks: note.tracks, gap: 0, needsText: true,
                                recordedAt: note.startedAt.addingTimeInterval(tail), origin: note.origin)
            return [piece, missing]
        }
        return [piece]
    }

    private static func base(_ source: Meeting, _ title: String, start: Double = 0) -> Meeting {
        var copy = Meeting(title: title.nonEmpty ?? source.title, origin: source.origin, appName: source.appName,
                           startedAt: source.startedAt.addingTimeInterval(start))
        copy.localOnly = source.localOnly
        copy.invitees = source.invitees
        copy.tags = source.tags
        copy.voiceContactIDs = source.voiceContactIDs
        copy.pinned = source.pinned
        return copy
    }

    public static func join(_ notes: [Meeting], title: String, fill: Bool) throws -> Meeting {
        let sorted = notes.sorted { $0.startedAt < $1.startedAt }
        guard sorted.count >= 2, Set(sorted.map(\.id)).count == sorted.count else { throw Failure.invalid }
        var result = base(sorted[0], title)
        var pieces: [Piece] = []
        var lastEnd = sorted[0].startedAt
        for note in sorted {
            var items = try timeline(note)
            guard !items.isEmpty else { throw Failure.invalid }
            let gap = max(0, note.startedAt.timeIntervalSince(lastEnd))
            guard gap.isFinite, !fill || gap <= 86_400 else { throw Failure.invalid }
            if fill { result.duration += gap }
            items[0].gap += gap
            for var item in items {
                item.start += result.duration
                pieces.append(item)
            }
            lastEnd = note.recordingEnd
            result.appendTranscript(note, at: result.duration)
            for mark in note.bookmarks {
                result.bookmarks.append(Bookmark(time: mark.time + result.duration, text: mark.text))
            }
            result.duration += note.duration
            result.localOnly = result.localOnly || note.localOnly
            result.pinned = result.pinned || note.pinned
            result.tags = Array(Set(result.tags + note.tags)).sorted()
            result.invitees = Array(Set(result.invitees + note.invitees)).sorted()
            if let ids = note.voiceContactIDs {
                result.voiceContactIDs = (result.voiceContactIDs ?? []).union(ids)
            }
        }
        result.notes = sorted.map(\.notes).filter { !$0.isEmpty }.joined(separator: "\n\n")
        result.tracks = AudioTrack.allCases.filter { track in pieces.contains { $0.tracks.contains(track) } }
        result.recordingEdit = RecordingEdit(group: UUID(), parents: sorted.map(\.id), pieces: pieces)
        result.transcriptComplete = sorted.allSatisfy { $0.transcriptComplete == true }
        return result
    }

    public static func split(_ note: Meeting, at cut: Double, first: String, second: String) throws -> [Meeting] {
        let pieces = try timeline(note)
        guard cut.isFinite, cut >= 0.1, cut <= note.duration - 0.1 else { throw Failure.invalid }
        let group = UUID()
        return try [false, true].map { tail in
            let start = tail ? cut : 0
            let end = tail ? note.duration : cut
            var part = base(note, tail ? second : first, start: start)
            part.duration = end - start
            let slices = pieces.compactMap { piece -> Piece? in
                let low = max(start, piece.start)
                let high = min(end, piece.end)
                guard high > low else { return nil }
                var item = piece
                item.offset += low - piece.start
                item.recordedAt = piece.recordedAt.addingTimeInterval(low - piece.start)
                item.start = low - start
                item.duration = high - low
                if item.start == 0 { item.gap = 0 }
                return item
            }
            guard let head = slices.first else { throw Failure.invalid }
            part.startedAt = head.recordedAt.addingTimeInterval(-head.start)
            part.recordingEdit = RecordingEdit(group: group, parents: [note.id], pieces: slices)
            part.tracks = note.tracks.filter { track in slices.contains { $0.tracks.contains(track) } }
            // With no word offsets, keep a crossing utterance intact with the part where it started.
            part.utterances = note.utterances.compactMap { original in
                guard (original.start >= cut) == tail else { return nil }
                var line = original
                line.start = min(part.duration, line.start - start)
                line.end = min(part.duration, line.end - start)
                return line
            }
            let ids = Set(part.utterances.map(\.speaker))
            part.speakers = note.speakers.filter { ids.contains($0.id) }
            if let examples = note.confirmedVoiceExamples {
                let kept = examples.intersection(part.utterances.map(\.id))
                if !kept.isEmpty { part.confirmedVoiceExamples = kept }
            }
            part.bookmarks = note.bookmarks.compactMap { original in
                guard (original.time >= cut) == tail else { return nil }
                var mark = original
                mark.time -= start
                return mark
            }
            if !tail { part.notes = note.notes }
            part.transcriptComplete = note.transcriptComplete
            if part.utterances.isEmpty && note.transcriptComplete != true {
                part.recordingEdit?.pieces = slices.map { piece in
                    var next = piece
                    next.needsText = true
                    return next
                }
            }
            return part
        }
    }
}

extension Meeting {
    // Live captions can end one or more clips before a sleep interruption.
    // Never infer holes inside reviewed text from ordinary conversational pauses.
    fileprivate var interruptedTail: Double? {
        guard state == .interrupted, transcriptComplete != true, let end = utterances.map(\.end).max(),
              end > 0, duration - end >= 10 else { return nil }
        return end
    }

    public var needsRecordingText: Bool {
        recordingEdit?.pieces.contains(where: \.needsText) ?? (utterances.isEmpty || interruptedTail != nil)
    }

    public var recordingEnd: Date {
        guard let last = recordingEdit?.pieces.last else { return startedAt.addingTimeInterval(duration) }
        return last.recordedAt.addingTimeInterval(last.duration + max(0, duration - last.end))
    }

    /// Speaker codes, model clip numbers and even line IDs can collide between recordings.
    /// Copy confirmed labels verbatim. Only a confirmed self designation establishes identity.
    public mutating func appendTranscript(_ other: Meeting, at offset: Double) {
        var mapping: [String: String] = [:]
        for person in other.speakers {
            if person.isMe, person.isIndividual, let me = speakers.first(where: {
                $0.isMe && $0.isIndividual && $0.name == person.name && $0.confirmedVoiceID == person.confirmedVoiceID
            }) {
                mapping[person.id] = me.id
                continue
            }
            let id = addSpeaker(name: person.name, isMe: person.isMe)
            mapping[person.id] = id
            let index = speakers.count - 1
            speakers[index].copyClassification(from: person)
            speakers[index].pendingVoice = person.pendingVoice
            speakers[index].suggestedName = person.suggestedName
            speakers[index].suggestionReason = person.suggestionReason
            speakers[index].voiceSuggestion = person.voiceSuggestion
            speakers[index].suggestedVoiceID = person.suggestedVoiceID
            speakers[index].confirmedVoiceID = person.confirmedVoiceID
        }
        // Every transcription starts numbering at zero. Allocate fresh IDs for
        // this source, preserving both within-request conflicts and legacy nils.
        let used = Set(utterances.compactMap(\.modelClip))
        var clips: [Int: Int] = [:]
        var next = 0
        for line in other.utterances {
            if let clip = line.modelClip, clips[clip] == nil {
                while used.contains(next) { next += 1 }
                clips[clip] = next
                next += 1
            }
            if mapping[line.speaker] == nil { mapping[line.speaker] = addSpeaker() }
            guard let code = mapping[line.speaker] else { continue }
            utterances.append(Utterance(speaker: code, start: offset + line.start, end: offset + line.end,
                                        text: line.text, track: line.track, overlap: line.overlap, edited: line.edited,
                                        modelClip: line.modelClip.flatMap { clips[$0] }))
            if line.reviewedSpeaker == line.speaker { utterances[utterances.count - 1].reviewedSpeaker = code }
            utterances[utterances.count - 1].shortAttribution = line.shortAttribution
            utterances[utterances.count - 1].voiceIssue = line.voiceIssue
            utterances[utterances.count - 1].reviewExcerpt = line.reviewExcerpt
            utterances[utterances.count - 1].voiceReference = line.voiceReference
            if other.confirmedVoiceExamples?.contains(line.id) == true, let copied = utterances.last {
                if confirmedVoiceExamples == nil { confirmedVoiceExamples = [] }
                confirmedVoiceExamples?.insert(copied.id)
            }
        }
    }
}
