import Foundation
import Synchronization

extension NotebookIntelligence {
    private struct PairState {
        var stream = TranscriptStream()
        var previous: [String: Int] = [:]
        var clips: [TranscriptClip] = []
    }

    /// Clip timestamps and IDs remain independent. Only exact, explicitly assigned
    /// letter labels can carry across the two turns of a single conversation.
    func readPair(_ track: AudioTrack, url: URL, ranges: [Range<Double>], first: Int, mine: Bool,
                  scratch: URL, request: PairRequest, preview: Preview?,
                  completed: @escaping @Sendable (TranscriptClip) throws -> Void) async throws -> [TranscriptClip] {
        let files = (0..<2).map { _ in scratch.appending(path: UUID().uuidString + ".wav") }
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        for offset in files.indices {
            try Task.checkCancellation()
            let range = ranges[first + offset]
            try AudioFiles.mix([url], start: range.lowerBound, duration: range.upperBound - range.lowerBound, to: files[offset])
        }
        try Task.checkCancellation()
        let count = mine ? 0 : references.count
        let rules = try transcriptionInstructions(useReferences: !mine)
        let state = Mutex(PairState())
        @Sendable func clip(_ offset: Int, _ lines: [VoiceLine], final: Bool) -> TranscriptClip {
            let values = mine ? lines.map { VoiceLine(start: $0.start, end: $0.end, text: $0.text, speakerID: 1) } : lines
            return TranscriptClip(track: track, index: first + offset, lines: values, isFinal: final, pairStart: first,
                                  start: ranges[first + offset].lowerBound)
        }
        try await request(rules, files[0], files[1], count > 0, { offset, delta in
            guard let preview, files.indices.contains(offset) else { return }
            let lines = state.withLock { value -> [VoiceLine]? in
                guard value.clips.count == offset else { return nil }
                return value.stream.append(delta, range: ranges[first + offset], index: first + offset,
                                           referenceCount: count, preceding: value.previous)
            }
            if let lines { preview(clip(offset, lines, final: false)) }
        }, { offset, response in
            let final = try state.withLock { value -> TranscriptClip in
                guard files.indices.contains(offset), value.clips.count == offset else { throw ModelError.invalidResponse }
                let segments = try AudioTranscript.segments(response).filter { !$0.text.trimmed.isEmpty }
                let lines = try AudioTranscript.lines(segments, range: ranges[first + offset], clip: first + offset,
                                                     referenceCount: count, preceding: value.previous)
                if offset == 0 {
                    for (segment, line) in zip(segments, lines) {
                        guard let name = segment.speaker?.trimmed, (1...3).contains(name.utf8.count),
                              name.utf8.allSatisfy({ (65...90).contains($0) }), let id = line.speakerID, id > 0 else { continue }
                        value.previous[name] = id
                    }
                }
                let result = clip(offset, lines, final: true)
                value.clips.append(result)
                value.stream = TranscriptStream()
                return result
            }
            try completed(final)
        })
        try Task.checkCancellation()
        let results = state.withLock { $0.clips }
        guard results.count == 2 else { throw ModelError.invalidResponse }
        return results
    }
}
