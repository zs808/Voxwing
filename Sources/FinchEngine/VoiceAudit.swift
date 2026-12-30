import Foundation

/// Transient, local evidence. No vectors, audio or suggested identities are
/// written to the meeting until the listener explicitly applies decisions.
public struct VoiceAudit: Sendable {
    public struct Clip: Identifiable, Sendable {
        public let id: UUID
        public let speaker: String
        public let track: AudioTrack
        public let range: Range<Double>
        fileprivate init(id: UUID, speaker: String, track: AudioTrack, range: Range<Double>) {
            self.id = id
            self.speaker = speaker
            self.track = track
            self.range = range
        }
        public init(line: Utterance, range: Range<Double>) {
            id = line.id
            speaker = line.speaker
            track = line.track
            self.range = range
        }
    }

    public struct Comparison: Identifiable, Sendable {
        public let original: Clip
        public let sample: Clip
        public let alternate: Clip?
        public var id: UUID { sample.id }
        public init(original: Clip, sample: Clip, alternate: Clip?) {
            self.original = original
            self.sample = sample
            self.alternate = alternate
        }
    }

    public let checked: Int
    public let eligible: Int
    public let references: Int
    public let conflicts: [Comparison]
    public let controls: [Comparison]
    // Reuse clean intervals when rescoring. Never retry a failed solo check
    // with the wider, potentially mixed audio from the same turn.
    var solo: [UUID: Range<Double>] = [:]
    var rejected: Set<UUID> = []

    public enum Decision: Sendable, Equatable {
        case keep, assignAlternate, flag(Utterance.VoiceIssue)
    }

    /// The model never makes an assignment. A rejection of A says nothing
    /// about whether C is correct. Recheck enrollment at save time too.
    public func applying(_ decisions: [UUID: Decision], to source: Meeting, directory: [KnownVoice],
                         timelines: [UUID: RecordingEdit]) -> Meeting? {
        guard !decisions.isEmpty else { return nil }
        let protected = VoiceRegrouping.protectedLines(source, directory: directory, timelines: timelines)
        var next = source
        next.saveBeforeRegroup()
        var applied = Set<UUID>()
        for row in conflicts + controls {
            guard let decision = decisions[row.id] else { continue }
            guard applied.insert(row.id).inserted, !protected.contains(row.id),
                  let i = next.utterances.firstIndex(where: { $0.id == row.id }),
                  next.utterances[i].speaker == row.original.speaker,
                  !next.utterances[i].unsuitableVoice else { return nil }
            switch decision {
            case .keep:
                next.utterances[i].reviewedSpeaker = row.original.speaker
            case .assignAlternate:
                guard let other = row.alternate, other.speaker != row.original.speaker,
                      next.speaker(other.speaker)?.isIndividual == true else { return nil }
                next.reassign(row.id, to: other.speaker)
            case .flag(let issue):
                next.utterances[i].voiceIssue = issue
            }
            if decision == .keep || decision == .assignAlternate || decision == .flag(.different) {
                let line = next.utterances[i]
                guard row.sample.track == line.track, row.sample.speaker == row.original.speaker,
                      row.sample.range.lowerBound >= line.start, row.sample.range.upperBound <= line.end,
                      !row.sample.range.isEmpty else { return nil }
                next.utterances[i].reviewExcerpt = (row.sample.range.lowerBound - line.start)..<(row.sample.range.upperBound - line.start)
            }
        }
        guard applied.count == decisions.count else { return nil }
        next.voiceChecks?.removeAll { applied.contains($0.id) }
        next.finishVoiceAudit(applied)
        return next
    }

    private struct Feature {
        let clip: Clip
        let first: [Float]
        let second: [Float]
    }

    /// Use the physical source of an edited turn for both inference and replay.
    static func location(_ note: Meeting, clip: Clip) -> (id: UUID, shift: Double, bounds: Range<Double>)? {
        guard let edit = note.recordingEdit else {
            return (note.id, 0, 0..<Double.greatestFiniteMagnitude)
        }
        guard let part = edit.pieces.first(where: {
            $0.tracks.contains(clip.track) && $0.start <= clip.range.lowerBound && $0.end >= clip.range.upperBound
        }) else { return nil }
        return (part.source, part.offset - part.start, part.offset..<(part.offset + part.duration))
    }

    public static func samples(_ clip: Clip, note: Meeting, vault: NotebookVault, enhanced: Bool) throws -> [Float] {
        guard let source = location(note, clip: clip) else { throw VoiceError.invalidAudio }
        let reader = try TurnAudio(vault.audio(clip.track, for: source.id, enhanced: enhanced))
        guard let pcm = try completeSamples(clip, reader: reader, shift: source.shift) else { throw VoiceError.invalidAudio }
        return pcm
    }

    /// Use the same completeness check before scoring and before playback.
    private static func completeSamples(_ clip: Clip, reader: TurnAudio, shift: Double) throws -> [Float]? {
        let samples = try reader.read((clip.range.lowerBound + shift)..<(clip.range.upperBound + shift), filling: true)
        let expected = (clip.range.upperBound - clip.range.lowerBound) * 16_000
        guard abs(Double(samples.count) - expected) <= 320, samples.contains(where: { $0.isFinite && $0 != 0 })
        else { return nil }
        return samples
    }

    static func candidates(_ note: Meeting) -> [Clip] {
        let shorts = note.unconfirmedBriefVoiceIDs
        var result: [Clip] = []
        for track in note.tracks {
            let lines = note.utterances.filter { $0.track == track }.sorted { $0.start < $1.start }
            var end = 0.0
            for (n, line) in lines.enumerated() {
                defer { end = max(end, line.end) }
                guard !line.unsuitableVoice, !shorts.contains(line.id), line.start.isFinite, line.end.isFinite else { continue }
                let lo = max(line.start, end) + 0.08
                let hi = min(line.end, n+1 < lines.count ? lines[n+1].start : line.end) - 0.08
                guard hi - lo >= 2.5 else { continue }
                let clip = Clip(line: line, range: lo..<min(hi, lo+10))
                if location(note, clip: clip) != nil { result.append(clip) }
            }
        }
        return result
    }

    // Evaluate the exact same cropped speech the listener hears. A different
    // speaker in either margin, or a long pause, disqualifies the window.
    private static func crop(_ clip: Clip, in note: Meeting, vault: NotebookVault, enhanced: Bool,
                             readers: inout [URL: TurnAudio], detector: SoloSpeech) throws -> Clip? {
        guard let source = location(note, clip: clip) else { return nil }
        let url = vault.audio(clip.track, for: source.id, enhanced: enhanced)
        if readers[url] == nil { readers[url] = try TurnAudio(url) }
        let centre = (clip.range.lowerBound + clip.range.upperBound) / 2
        let start = centre + source.shift - 6
        let lo = max(start, source.bounds.lowerBound), hi = min(start + 12, source.bounds.upperBound)
        guard hi > lo, let reader = readers[url] else { return nil }
        let raw = try reader.read(lo..<hi, filling: true)
        let pad = Int(((lo - start) * 16_000).rounded())
        guard pad >= 0, pad < 192_000, !raw.isEmpty else { return nil }
        var audio = [Float](repeating: 0, count: 192_000)
        let count = min(raw.count, audio.count - pad)
        audio.replaceSubrange(pad..<(pad + count), with: raw.prefix(count))
        guard let range = try detector.select(audio, within: clip.range) else { return nil }
        return Clip(id: clip.id, speaker: clip.speaker, track: clip.track, range: range)
    }

    @concurrent public static func run(_ note: Meeting, vault: NotebookVault, directory: [KnownVoice],
                                       timelines: [UUID: RecordingEdit], enhanced: Bool, backend: TurnBackend,
                                       progress: NotebookIntelligence.Progress) async throws -> Self {
        let protected = VoiceRegrouping.protectedLines(note, directory: directory, timelines: timelines)
        let confirmed = note.confirmedVoiceExamples ?? []
        let chosen = note.meetingVoiceSamples ?? []
        let people = note.speakers.filter { !$0.isMe && $0.isIndividual && !$0.name.trimmed.isEmpty }
        let groups = Dictionary(grouping: candidates(note), by: \.speaker)
        let defaults = note.speakerExamples
        let detector = try SoloSpeech()
        let first = try TurnExtractor(backend: backend)
        let second = try TurnExtractor(verify: true, backend: backend)
        var readers: [URL: TurnAudio] = [:]
        func feature(_ clip: Clip) throws -> Feature? {
            try Task.checkCancellation()
            guard let clean = try crop(clip, in: note, vault: vault, enhanced: enhanced, readers: &readers, detector: detector),
                  let source = location(note, clip: clean) else { return nil }
            let url = vault.audio(clip.track, for: source.id, enhanced: enhanced)
            guard let reader = readers[url], let pcm = try completeSamples(clean, reader: reader, shift: source.shift),
                  let a = first.embedding(pcm), let b = second.embedding(pcm) else { return nil }
            return Feature(clip: clean, first: a, second: b)
        }
        var bank: [Feature] = []
        var solo: [UUID: Range<Double>] = [:]
        var rejected = Set<UUID>()
        var attempts = Set<UUID>()
        for person in people {
            guard let rows = groups[person.id] else { continue }
            let trusted = rows.filter { confirmed.contains($0.id) || chosen.contains($0.id) }
            let preferred = defaults[person.id]?.id
            let examples = trusted.isEmpty ? rows.sorted {
                if ($0.id == preferred) != ($1.id == preferred) { return $0.id == preferred }
                return $0.range.upperBound - $0.range.lowerBound > $1.range.upperBound - $1.range.lowerBound
            } : trusted
            for row in examples {
                attempts.insert(row.id)
                if let sample = try feature(row) {
                    bank.append(sample)
                    solo[row.id] = sample.clip.range
                    break
                }
                rejected.insert(row.id)
            }
        }
        guard bank.count >= 2 else {
            return Self(checked: 0, eligible: 0, references: bank.count, conflicts: [], controls: [])
        }
        let bySpeaker = Dictionary(uniqueKeysWithValues: bank.map { ($0.clip.speaker, $0) })
        let rows = bank.flatMap { groups[$0.clip.speaker] ?? [] }.filter {
            !protected.contains($0.id) && !attempts.contains($0.id)
        }
        var conflicts: [Comparison] = []
        var controls: [String: [Comparison]] = [:]
        var checked = 0
        for (i, row) in rows.enumerated() {
            if i % 5 == 0 || i+1 == rows.count {
                await progress(String(format: String(localized: "Checking all speakers · %@/%@"), "\(i+1)", "\(rows.count)"))
            }
            guard let original = bySpeaker[row.speaker], let sample = try feature(row) else {
                rejected.insert(row.id)
                continue
            }
            solo[row.id] = sample.clip.range
            checked += 1
            func best(_ key: KeyPath<Feature, [Float]>) -> TurnReview.Hit? {
                var scores: [UUID: Float] = [:]
                for ref in bank {
                    guard let score = VoiceQuality.cosine(sample[keyPath: key], ref[keyPath: key]) else { return nil }
                    scores[ref.clip.id] = score
                }
                return TurnReview.best(scores)
            }
            guard let a = best(\.first), let b = best(\.second), a.id == b.id else { continue }
            if a.id == original.clip.id {
                if a.score >= 0.45, b.score >= 0.38 {
                    controls[row.speaker, default: []].append(Comparison(original: original.clip, sample: sample.clip, alternate: nil))
                }
            } else if TurnReview.challenge(a, duration: sample.clip.range.upperBound - sample.clip.range.lowerBound,
                                          against: original.clip.id), TurnReview.agrees(a, b),
                      let other = bank.first(where: { $0.clip.id == a.id }) {
                conflicts.append(Comparison(original: original.clip, sample: sample.clip, alternate: other.clip))
            }
        }
        try Task.checkCancellation()
        return Self(checked: checked, eligible: rows.count, references: bank.count,
                    conflicts: conflicts.sorted { $0.sample.range.lowerBound < $1.sample.range.lowerBound },
                    controls: people.compactMap { controls[$0.id]?.randomElement() }, solo: solo, rejected: rejected)
    }
}
