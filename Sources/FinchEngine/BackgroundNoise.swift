import Foundation

/// Classify only whole anonymous groups. A single normal-volume turn keeps
/// the entire group visible. Compare original audio on the same device/file.
public enum BackgroundNoise {
    private struct Sample {
        let url: URL
        let range: Range<Double>
    }

    private static func sample(_ line: Utterance, in note: Meeting, vault: NotebookVault) -> Sample? {
        guard line.start.isFinite, line.end.isFinite, line.start >= 0, line.end - line.start >= 0.2,
              !line.overlap, note.tracks.contains(line.track) else { return nil }
        var source = note.id
        var start = line.start
        if let edit = note.recordingEdit {
            // Skip edit seams and inserted silence. No need to render an entire meeting.
            guard let piece = edit.pieces.first(where: {
                $0.tracks.contains(line.track) && $0.start <= line.start && line.end <= $0.end
            }) else { return nil }
            source = piece.source
            start = piece.offset + (line.start - piece.start)
        }
        let seconds = min(6, line.end - line.start)
        guard start.isFinite, start >= 0, start + seconds <= 86_400 * 365 else { return nil }
        return Sample(url: vault.audio(line.track, for: source), range: start..<(start + seconds))
    }

    /// Loudest 100 ms RMS, including a final overlapping window. Silence
    /// around an actual word must not dilute the word into the background.
    static func loudest(_ pcm: [Float]) -> Double? {
        let width = 1_600
        guard pcm.count >= width else { return nil }
        var maximum = 0.0
        var start = 0
        while true {
            let power = pcm[start..<(start + width)].reduce(0.0) { $0 + Double($1) * Double($1) }
            guard power.isFinite else { return nil }
            maximum = max(maximum, power / Double(width))
            if start + width == pcm.count { break }
            start = min(start + width, pcm.count - width)
        }
        return 10 * log10(max(1e-10, maximum))
    }

    @concurrent public static func detect(_ note: Meeting, vault: NotebookVault, directory: [KnownVoice],
                                          timelines: [UUID: RecordingEdit] = [:]) async throws -> [String: Int] {
        guard note.state != .recording, !note.tracks.isEmpty, note.transcriptClockStart == nil,
              note.speakers.contains(where: \.canDetectNoise) else { return [:] }
        let groups = Dictionary(grouping: note.utterances, by: \.speaker)
        let protected = VoiceRegrouping.protectedLines(note, directory: directory, timelines: timelines)
        let disputed = Set((note.voiceChecks ?? []).map(\.speaker))
        var candidates: [String: [Sample]] = [:]
        for speaker in note.speakers where speaker.canDetectNoise && !disputed.contains(speaker.id) {
            guard let turns = groups[speaker.id], turns.count <= 2,
                  turns.allSatisfy({ !protected.contains($0.id) && !$0.overlap }),
                  turns.reduce(0.0, { $0 + ($1.end - $1.start) }) <= 6,
                  turns.reduce(0, { $0 + $1.text.trimmed.prefix(17).count }) <= 16 else { continue }
            let clips = turns.compactMap { sample($0, in: note, vault: vault) }
            if clips.count == turns.count { candidates[speaker.id] = clips }
        }
        guard !candidates.isEmpty else { return [:] }
        let urls = Set(candidates.values.flatMap { $0.map(\.url) })
        let noise = note.noiseIDs
        var anchors: [URL: [Sample]] = [:]
        for line in note.utterances where line.end - line.start >= 2 && !noise.contains(line.speaker) {
            guard candidates[line.speaker] == nil, let clip = sample(line, in: note, vault: vault),
                  urls.contains(clip.url) else { continue }
            anchors[clip.url, default: []].append(clip)
        }
        var readers: [URL: TurnAudio] = [:]
        func level(_ clip: Sample) throws -> Double? {
            try Task.checkCancellation()
            guard let reader = readers[clip.url], let pcm = try? reader.read(clip.range),
                  pcm.count >= Int((clip.range.upperBound - clip.range.lowerBound) * 16_000) - 2 else { return nil }
            return loudest(pcm)
        }
        var baseline: [URL: Double] = [:]
        for (url, clips) in anchors where clips.count >= 3 {
            guard let reader = try? TurnAudio(url) else { continue }
            readers[url] = reader
            let count = min(clips.count, 25)
            let levels = try (0..<count).compactMap { try level(clips[$0 * clips.count / count]) }.sorted()
            if levels.count >= 3 { baseline[url] = levels[(levels.count - 1) / 2] }
        }
        var found: [String: Int] = [:]
        for (id, clips) in candidates {
            let gaps = try clips.compactMap { clip -> Double? in
                guard let normal = baseline[clip.url], let db = try level(clip),
                      db <= -40, normal - db >= 18 else { return nil }
                return normal - db
            }
            if gaps.count == clips.count, let gap = gaps.min() { found[id] = Int(gap.rounded(.down)) }
        }
        return found
    }
}
