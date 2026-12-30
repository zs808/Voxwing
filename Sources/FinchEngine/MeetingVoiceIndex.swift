import Foundation

extension Meeting {
    /// Offer only solo audio inside the first ten seconds of a row. Trim
    /// overlapping edges on the playback copy, never on the transcript.
    public var meetingVoiceChoices: [String: [Utterance]] {
        var result: [String: [Utterance]] = [:]
        let valid = Set(speakers.filter { !$0.isMe && $0.isIndividual }.map(\.id))
        let shorts = unconfirmedBriefVoiceIDs
        for track in tracks {
            let rows = utterances.filter { $0.track == track }.sorted { $0.start < $1.start }
            var previous = 0.0
            for (i, line) in rows.enumerated() {
                defer { previous = max(previous, line.end) }
                let start = max(line.start, previous)
                let end = min(line.start + 10, line.end, i + 1 < rows.count ? rows[i+1].start : line.end)
                guard valid.contains(line.speaker), !shorts.contains(line.id), !line.unsuitableVoice, line.start >= 0,
                      line.start.isFinite, line.end.isFinite, end - start >= 1.5 else { continue }
                if let edit = recordingEdit, !edit.pieces.contains(where: {
                    $0.tracks.contains(track) && $0.start <= start && end <= $0.end
                }) { continue }
                var excerpt = line
                excerpt.start = start
                excerpt.end = end
                result[line.speaker, default: []].append(excerpt)
            }
        }
        func priority(_ line: Utterance) -> Int {
            if meetingVoiceSamples?.contains(line.id) == true { return 2 }
            if confirmedVoiceExamples?.contains(line.id) == true { return 1 }
            return 0
        }
        return result.mapValues { items in
            items.sorted {
                if priority($0) != priority($1) { return priority($0) > priority($1) }
                return min($0.end - $0.start, 10) > min($1.end - $1.start, 10)
            }
        }
    }

}

/// A single-meeting, in-memory feature cache. No names, audio, or transcript
/// text. Only human-selected excerpts participate in the reference bank.
public struct MeetingVoiceIndex: Sendable {
    struct Pair: Sendable {
        let first: [Float]
        let second: [Float]
    }
    private struct Audio: Hashable, Sendable {
        let url: URL
        let size: Int
        let modified: Date
        let file: Int
    }
    private struct Key: Hashable, Sendable {
        let audio: Audio
        let range: Range<Double>
    }

    public let meetingID: UUID
    public let backend: TurnBackend
    private var features: [Key: Pair] = [:]
    public var count: Int { features.count }
    public private(set) var extracted = 0

    public init(meetingID: UUID, backend: TurnBackend) {
        self.meetingID = meetingID
        self.backend = backend
    }

    public enum Failure: LocalizedError {
        case invalidSample
        public var errorDescription: String? {
            String(localized: "Choose clear solo speech of at least 1.5 seconds for each speaker. No turns were moved.")
        }
    }

    /// A sole reference has no runner-up. Require higher absolute similarity
    /// than a multi-person ranking, and reject disagreement on either model.
    static func match(_ query: Pair, bank: [String: [Pair]], duration: Double = 1.5, shortTurn: Bool = false) -> String? {
        decision(query, bank: bank, duration: duration, shortTurn: shortTurn).winner
    }

    /// A rejected sample is evidence against that specific speaker only.
    /// Never lower the runner-up threshold or promote someone else on a veto.
    static func decision(_ query: Pair, bank: [String: [Pair]], duration: Double, shortTurn: Bool,
                         current: String? = nil, negatives: [String: [Pair]] = [:]) -> (winner: String?, suspect: Bool) {
        guard duration >= 0.8 else { return (nil, false) }
        func contradicts(_ speaker: String?, first: Float = 0, second: Float = 0) -> Bool {
            guard let speaker, let examples = negatives[speaker] else { return false }
            return examples.contains { negative in
                guard let a = VoiceQuality.cosine(negative.first, query.first),
                      let b = VoiceQuality.cosine(negative.second, query.second) else { return false }
                return a >= 0.48 && b >= 0.40 && (first - a < 0.12 || second - b < 0.10)
            }
        }
        func rank(_ select: (Pair) -> [Float]) -> (id: String, score: Float, gap: Float)? {
            let scores = bank.compactMap { id, samples -> (String, Float)? in
                let top = samples.compactMap { VoiceQuality.cosine(select($0), select(query)) }.sorted(by: >).prefix(3)
                guard !top.isEmpty else { return nil }
                return (id, top.reduce(0,+) / Float(top.count))
            }.sorted { $0.1 > $1.1 }
            guard scores.count == bank.count, let first = scores.first else { return nil }
            return (first.0, first.1, first.1 - (scores.dropFirst().first?.1 ?? 0))
        }
        guard let primary = rank({ $0.first }), let verifier = rank({ $0.second }) else {
            return (nil, contradicts(current))
        }
        let candidate = primary.id
        let suspect = contradicts(current) || (current != nil && primary.score >= 0.48 && verifier.score >= 0.40 &&
                                              (candidate != current || verifier.id != current))
        guard candidate == verifier.id else { return (nil, suspect) }
        if contradicts(candidate, first: primary.score, second: verifier.score) { return (nil, true) }
        // Very short turns need strong independent evidence. The old group
        // must never decide which reference wins, even for a named speaker.
        let reliable: Bool
        if duration < 1.5 || shortTurn {
            reliable = TurnReview.strongShortPrimary(primary.score, gap: primary.gap) &&
                TurnReview.strongShortVerifier(verifier.score, gap: verifier.gap)
        } else if bank.count == 1 {
            reliable = primary.score >= 0.55 && verifier.score >= 0.48
        } else {
            let missing = current.map { bank[$0] == nil } ?? false
            reliable = primary.score >= (missing ? 0.55 : 0.48) && primary.gap >= 0.12 &&
                verifier.score >= (missing ? 0.48 : 0.40) && verifier.gap >= 0.10
        }
        return reliable ? (candidate, false) : (nil, suspect)
    }

    @concurrent public func classify(_ note: Meeting, vault: NotebookVault, enhanced: Bool,
                                     directory: [KnownVoice], timelines: [UUID: RecordingEdit] = [:],
                                     audit: VoiceAudit? = nil,
                                     progress: NotebookIntelligence.Progress) async throws -> (VoiceRegrouping, Self) {
        let ids = note.meetingVoiceSamples ?? []
        guard note.id == meetingID, audit == nil || (note.canUndoAudit && note.auditRematch == nil),
              note.state != .recording, !note.tracks.isEmpty else { throw Failure.invalidSample }
        let choices = note.meetingVoiceChoices
        let selections = choices.mapValues { $0.filter { ids.contains($0.id) } }.filter { !$0.value.isEmpty }
        // A legacy sample may now belong to noise or the dedicated local
        // track. Only eligible speakers participate in the current ranking.
        guard audit != nil || !selections.isEmpty else { throw Failure.invalidSample }
        try Task.checkCancellation()
        var next = Self(meetingID: meetingID, backend: backend)
        var readers: [URL: TurnAudio] = [:]
        var assets: [URL: Audio] = [:]
        var files: [UUID: [AudioTrack: URL]] = [:]
        var primary: TurnExtractor?
        var verifier: TurnExtractor?
        func pair(_ track: AudioTrack, _ range: Range<Double>) throws -> Pair? {
            try Task.checkCancellation()
            var source = meetingID
            var start = range.lowerBound
            let length = range.upperBound - start
            if let edit = note.recordingEdit {
                guard let piece = edit.pieces.first(where: {
                    $0.tracks.contains(track) && $0.start <= start && $0.end >= range.upperBound
                }) else { return nil }
                source = piece.source
                start = piece.offset + (start - piece.start)
            }
            guard start.isFinite, start >= 0, start <= 86_400 * 365, length >= 0.8 else { return nil }
            let url = files[source]?[track] ?? vault.audio(track, for: source, enhanced: enhanced)
            files[source, default: [:]][track] = url
            if assets[url] == nil {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let modified = attrs[.modificationDate] as? Date, let size = attrs[.size] as? NSNumber,
                      let file = attrs[.systemFileNumber] as? NSNumber else { return nil }
                assets[url] = Audio(url: url, size: size.intValue, modified: modified, file: file.intValue)
            }
            guard let asset = assets[url] else { return nil }
            let key = Key(audio: asset, range: start..<(start + length))
            if let cached = features[key] ?? next.features[key] {
                next.features[key] = cached
                return cached
            }
            if readers[url] == nil { readers[url] = try TurnAudio(url) }
            guard let pcm = try readers[url]?.read(key.range, filling: true),
                  pcm.count >= Int(length * 16_000) - (audit == nil ? 2 : 320) else { return nil }
            if primary == nil { primary = try TurnExtractor(backend: backend) }
            if verifier == nil { verifier = try TurnExtractor(verify: true, backend: backend) }
            guard let a = primary?.embedding(pcm), let b = verifier?.embedding(pcm) else { return nil }
            let result = Pair(first: a, second: b)
            next.extracted += 1
            next.features[key] = result
            return result
        }
        if let audit {
            let result = try await audit.rematch(note, choices: choices, directory: directory, timelines: timelines,
                                                 extract: pair, progress: progress)
            return (result, next)
        }
        var bank: [String: [Pair]] = [:]
        for (speaker, samples) in selections {
            for line in samples {
                guard let feature = try pair(line.track, line.start..<min(line.end, line.start+10)) else {
                    throw Failure.invalidSample
                }
                bank[speaker, default: []].append(feature)
            }
        }
        let locked = VoiceRegrouping.protectedLines(note, directory: directory, timelines: timelines)
        // A reference identifies only its own excerpt. Recheck the rest of
        // its group and all other groups against the entire saved roster.
        let probes = note.tracks.flatMap { TurnReview.probes(note, track: $0) }
            .filter { $0.length >= 0.8 && !locked.contains($0.line.id) }
        var moves: [UUID: String] = [:]
        for (i, probe) in probes.enumerated() {
            if i % 32 == 0 || i + 1 == probes.count {
                await progress(String(format: String(localized: "Checking all speakers · %@/%@"), "\(i+1)", "\(probes.count)"))
            }
            guard let feature = try pair(probe.line.track, probe.range),
                  let winner = Self.match(feature, bank: bank, duration: probe.length, shortTurn: probe.line.requiresStrongVoiceMatch),
                  winner != probe.line.speaker || (probe.line.isShortTurnCandidate && probe.line.shortAttribution != .verified)
            else { continue }
            moves[probe.line.id] = winner
        }
        try Task.checkCancellation()
        var prepared = note
        if !moves.isEmpty { prepared.saveBeforeRegroup() }
        let result = VoiceRegrouping.finish(note, prepared: prepared, targets: moves, protected: locked,
                                             meetingOnly: true)
        return (result, next)
    }
}
