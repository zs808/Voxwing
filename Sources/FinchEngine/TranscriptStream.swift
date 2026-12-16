import Foundation
import Synchronization

/// One clip replaces its own provisional lines. The final response always wins.
public struct TranscriptClip: Sendable {
    public let track: AudioTrack
    public let index: Int
    public let lines: [VoiceLine]
    public let isFinal: Bool
    public let pairStart: Int?
    let words: Bool

    init(track: AudioTrack, index: Int, lines: [VoiceLine], isFinal: Bool, words: Bool = false, pairStart: Int? = nil) {
        self.track = track
        self.index = index
        self.lines = lines
        self.isFinal = isFinal
        self.pairStart = pairStart
        self.words = words
    }
}

/// Scan only the top-level segments array, never display arbitrary model text.
/// Each JSON object is decoded once, even when a string or escape crosses deltas.
struct TranscriptStream {
    private var header: [UInt8] = []
    private var object = Data()
    private var depth = 0
    private var quoted = false
    private var escaped = false
    private var started = false
    private var stopped = false
    private var segments: [SpeechResponse.Segment] = []
    private var lastUpdate: ContinuousClock.Instant?
    private var received = 0

    mutating func append(_ delta: String, range: Range<Double>, index: Int, referenceCount: Int,
                         preceding: [String: Int] = [:]) -> [VoiceLine]? {
        guard !stopped else { return nil }
        received += delta.utf8.count
        guard received <= 2_000_000 else { stopped = true; return nil }
        let previous = segments.count
        for byte in delta.utf8 {
            if !started {
                if header.isEmpty && byte != 123 { continue }
                if [9, 10, 13, 32].contains(byte) { continue }
                header.append(byte)
                if byte == 91 {
                    guard header == Array(#"{"segments":["#.utf8) else { stopped = true; return nil }
                    started = true
                } else if header.count > 32 { stopped = true; return nil }
                continue
            }
            if depth == 0 {
                if [9, 10, 13, 32, 44].contains(byte) { continue }
                guard byte == 123 else { stopped = true; break }
            }
            object.append(byte)
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 34: quoted = true
            case 123: depth += 1
            case 125:
                depth -= 1
                if depth == 0 {
                    guard segments.count < 5_000,
                          let item = try? JSONDecoder().decode(SpeechResponse.Segment.self, from: object)
                    else { stopped = true; return nil }
                    segments.append(item)
                    object.removeAll(keepingCapacity: true)
                }
            default: break
            }
        }
        guard segments.count > previous else { return nil }
        let now = ContinuousClock.now
        if let lastUpdate, !stopped, now - lastUpdate < .milliseconds(120) { return nil }
        lastUpdate = now
        return try? AudioTranscript.lines(segments, range: range, clip: index, referenceCount: referenceCount,
                                          preceding: preceding)
    }
}

extension NotebookIntelligence {
    public typealias Preview = @Sendable (TranscriptClip) -> Void

    public var supportsTranscriptPreview: Bool {
        config.supportsAudio != false && config.speech == nil &&
            (config.provider == .codex || (config.provider == .openAI && config.api == .responses))
    }

    func transcribeTrack(_ track: AudioTrack, url: URL, ranges: [Range<Double>], continuePairs: Bool = false,
                         mine: Bool, scratch: URL,
                         preview: Preview?, progress: Progress) async throws -> [TranscriptClip] {
        let parallel = supportsTranscriptPreview
        let paired = continuePairs && parallel && config.provider == .codex && pairRequest != nil
        let stride = paired ? 2 : 1
        let window = parallel ? ModelClient.codexSessionLimit : 1
        let label = NSLocalizedString(track.rawValue, comment: "")
        @Sendable func report(_ done: Int) async {
            await progress(String(format: String(localized: "Transcribing %@ · %@ of %@ complete"),
                                  label, "\(done)", "\(ranges.count)"))
        }
        try Task.checkCancellation()
        await report(0)
        // A pair only returns to the task group after both turns. Count each
        // validated answer as it settles, including while its sibling is running.
        let completions = AsyncStream<Void>.makeStream()
        defer { completions.continuation.finish() }
        async let reporting: Void = {
            var done = 0
            for await _ in completions.stream {
                done += 1
                await report(done)
            }
        }()
        let completed: Preview = { clip in
            preview?(clip)
            if clip.isFinal { completions.continuation.yield(()) }
        }
        let readClip: @Sendable (Int) async throws -> TranscriptClip = { index in
            try Task.checkCancellation()
            let range = ranges[index]
            let file = scratch.appending(path: UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: file) }
            try AudioFiles.mix([url], start: range.lowerBound, duration: range.upperBound - range.lowerBound, to: file)
            var onDelta: ModelClient.AnswerDelta?
            if let preview, parallel {
                let stream = Mutex(TranscriptStream())
                onDelta = { delta in
                    if let lines = stream.withLock({ $0.append(delta, range: range, index: index,
                                                               referenceCount: mine ? 0 : references.count) }) {
                        preview(TranscriptClip(track: track, index: index, lines: lines, isFinal: false))
                    }
                }
            }
            let batch = try await recognize(file, range: range, clip: index, preserveWords: true,
                                            useReferences: !mine, onDelta: onDelta)
            let lines = mine ? batch.lines.map { VoiceLine(start: $0.start, end: $0.end, text: $0.text, speakerID: 1) } : batch.lines
            return TranscriptClip(track: track, index: index, lines: lines, isFinal: true, words: batch.words)
        }
        let readGroup: @Sendable (Int) async throws -> [TranscriptClip] = { index in
            if paired, index + 1 < ranges.count, let pairRequest {
                return try await readPair(track, url: url, ranges: ranges, first: index, mine: mine,
                                          scratch: scratch, request: pairRequest, preview: preview, completed: completed)
            }
            let clip = try await readClip(index)
            completed(clip)
            return [clip]
        }
        let sorted = try await withThrowingTaskGroup(of: [TranscriptClip].self) { group in
            defer { group.cancelAll() }
            var next = 0
            var results: [TranscriptClip] = []
            for _ in 0..<window where next < ranges.count {
                try Task.checkCancellation()
                let index = next
                group.addTask { try await readGroup(index) }
                next += stride
            }
            while let result = try await group.next() {
                try Task.checkCancellation()
                results.append(contentsOf: result)
                if next < ranges.count {
                    let index = next
                    group.addTask { try await readGroup(index) }
                    next += stride
                }
            }
            try Task.checkCancellation()
            return results.sorted { $0.index < $1.index }
        }
        completions.continuation.finish()
        await reporting
        try Task.checkCancellation()
        return sorted
    }
}
