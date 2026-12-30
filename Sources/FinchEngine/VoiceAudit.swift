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

    public static var empty: Self { Self(checked: 0, eligible: 0, references: 0, conflicts: [], controls: []) }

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
    static func completeSamples(_ clip: Clip, reader: TurnAudio, shift: Double) throws -> [Float]? {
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
    static func crop(_ clip: Clip, in note: Meeting, vault: NotebookVault, enhanced: Bool,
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
}
