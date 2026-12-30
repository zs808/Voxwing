import Foundation

extension Meeting {
    /// The rename popover plays the first longest solo turn, capped at ten seconds.
    public var speakerExamples: [String: Utterance] {
        var result: [String: Utterance] = [:]
        let shorts = unconfirmedBriefVoiceIDs
        for line in utterances where !line.unsuitableVoice && !shorts.contains(line.id) {
            if let best = result[line.speaker],
               min(10, best.end - best.start) >= min(10, line.end - line.start) { continue }
            result[line.speaker] = line
        }
        return result
    }
}

extension EnrollmentClip {
    /// Match the exact excerpt offered by the rename sheet, never the other
    /// turns that happen to share its provisional speaker number.
    public static func example(in note: Meeting, speaker: String, preview: UUID? = nil) -> Self? {
        let selected = preview.map { id in note.utterances.first { $0.id == id && $0.speaker == speaker } }
        guard let line = selected ?? note.speakerExamples[speaker], !line.unsuitableVoice else { return nil }
        let end = min(line.end, line.start + 10)
        guard end - line.start >= 3, !note.utterances.contains(where: {
            $0.id != line.id && $0.track == line.track && $0.start < end && $0.end > line.start
        }) else { return nil }
        return EnrollmentClip(id: line.id, speaker: speaker, track: line.track, range: line.start..<end, text: line.text)
    }

    private func excerpt(_ note: Meeting, vault: NotebookVault, enhanced: Bool) -> (URL, Range<Double>)? {
        var source = note.id
        var start = range.lowerBound
        if let edit = note.recordingEdit {
            guard let piece = edit.pieces.first(where: {
                $0.tracks.contains(track) && $0.start <= start && $0.end >= range.upperBound
            }) else { return nil }
            source = piece.source
            start = start - piece.start + piece.offset
        }
        return (vault.audio(track, for: source, enhanced: enhanced), start..<(start + duration))
    }

    @concurrent public static func rank(_ clips: [Self], note: Meeting, contacts: [KnownVoice],
                                         targets: [String: UUID], vault: NotebookVault,
                                         enhanced: Bool, dual: Bool) async throws -> [UUID: VoiceQuality.Rank] {
        let engine = dual ? try TurnExtractor() : nil
        var readers: [URL: TurnAudio] = [:]
        var result: [UUID: VoiceQuality.Rank] = [:]
        for clip in clips {
            try Task.checkCancellation()
            guard let (url, range) = clip.excerpt(note, vault: vault, enhanced: enhanced) else { continue }
            if readers[url] == nil { readers[url] = try TurnAudio(url) }
            let samples = try readers[url]?.read(range) ?? []
            let contact = contacts.first { $0.id == targets[clip.speaker] }
            result[clip.id] = VoiceQuality.rank(samples, embedding: engine?.embedding(samples),
                contact: contact, directory: contacts, source: note.id, line: clip.id)
        }
        return result
    }

    @concurrent public static func condition(_ item: KnownVoice.Evidence, note: Meeting,
                                               vault: NotebookVault) async -> KnownVoice.RecordingCondition? {
        guard !Task.isCancelled, note.id == item.source, note.tracks.contains(item.track),
              item.start.isFinite, item.start >= 0, (0.8...12).contains(item.seconds) else { return nil }
        let clip = Self(id: item.line, speaker: "", track: item.track,
                        range: item.start..<(item.start + item.seconds), text: "")
        guard let (url, range) = clip.excerpt(note, vault: vault, enhanced: item.enhanced),
              let pcm = try? TurnAudio(url).read(range, filling: true),
              abs(Double(pcm.count) - item.seconds * 16_000) <= 320 else { return nil }
        return VoiceSignal(pcm).condition
    }

    @concurrent public static func rating(_ item: KnownVoice.Evidence, note: Meeting, vault: NotebookVault,
                                         person: KnownVoice, directory: [KnownVoice]) async -> VoiceQuality.Rank? {
        if let rating = item.rating { return rating }
        guard !Task.isCancelled, note.id == item.source, note.tracks.contains(item.track),
              item.start.isFinite, item.start >= 0, (3...10.001).contains(item.seconds) else { return nil }
        let clip = Self(id: item.line, speaker: "", track: item.track,
                        range: item.start..<(item.start + item.seconds), text: "")
        guard let (url, range) = clip.excerpt(note, vault: vault, enhanced: item.enhanced),
              let pcm = try? TurnAudio(url).read(range), !pcm.isEmpty else { return nil }
        var comparison = person
        comparison.evidence = person.evidence?.filter {
            $0.value.source != item.source || $0.value.line != item.line
        }
        return VoiceQuality.rank(pcm, embedding: item.primary, contact: comparison, directory: directory,
                                 source: item.source, line: item.line)
    }

    @concurrent public static func evidence(_ clips: [Self], note: Meeting, vault: NotebookVault,
                                             enhanced: Bool, dual: Bool,
                                             ratings: [UUID: VoiceQuality.Rank] = [:]) async throws -> [UUID: KnownVoice.Evidence] {
        guard !clips.isEmpty else { return [:] }
        let primary = dual ? try TurnExtractor() : nil
        let verifier = dual ? try TurnExtractor(verify: true) : nil
        var result: [UUID: KnownVoice.Evidence] = [:]
        var readers: [URL: TurnAudio] = [:]
        for clip in clips {
            try Task.checkCancellation()
            var item = KnownVoice.Evidence(source: note.id, line: clip.id, track: clip.track,
                start: clip.range.lowerBound, seconds: clip.duration, enhanced: enhanced)
            item.rating = ratings[clip.id]
            if let (url, range) = clip.excerpt(note, vault: vault, enhanced: enhanced), let primary, let verifier {
                if readers[url] == nil { readers[url] = try TurnAudio(url) }
                let pcm = try readers[url]?.read(range) ?? []
                item.condition = VoiceSignal(pcm).condition
                item.primary = primary.embedding(pcm)
                item.verifier = verifier.embedding(pcm)
                if item.rating == nil, !pcm.isEmpty {
                    item.rating = VoiceQuality.rank(pcm, embedding: item.primary, contact: nil,
                                                   directory: [], source: note.id, line: clip.id)
                }
            }
            result[clip.id] = item
        }
        return result
    }
}
