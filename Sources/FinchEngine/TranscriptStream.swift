import Foundation
import Synchronization

/// One clip replaces its own provisional lines. The final response always wins.
public struct TranscriptClip: Sendable {
    public let track: AudioTrack
    public let index: Int
    public let lines: [VoiceLine]
    public let isFinal: Bool
    public let pairStart: Int?
    public let attempt: Int
    let start: Double
    let words: Bool

    init(track: AudioTrack, index: Int, lines: [VoiceLine], isFinal: Bool, words: Bool = false, pairStart: Int? = nil,
         start: Double = 0, attempt: Int = 0) {
        self.start = start
        self.attempt = attempt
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
        let transcriber = config.transcriber
        return transcriber.supportsAudio != false && transcriber.usesInlineAudio
    }

    func transcribeTrack(_ track: AudioTrack, url: URL, ranges: [Range<Double>], plan: TranscriptionPlan, continuePairs: Bool = false,
                         mine: Bool, scratch: URL,
                         preview: Preview?, progress: Progress) async throws -> [TranscriptClip] {
        let parallel = supportsTranscriptPreview
        let paired = continuePairs && parallel && config.provider == .codex && pairRequest != nil &&
            zip(ranges, ranges.dropFirst()).allSatisfy { $1.upperBound - $0.lowerBound <= plan.conversationBudget }
        let stride = paired ? 2 : 1
        let window = parallel ? ModelClient.codexSessionLimit : 1
        let label = NSLocalizedString(track.rawValue, comment: "")
        @Sendable func report(_ done: Int, _ total: Int) async {
            await progress(String(format: String(localized: "Transcribing %@ · %@ of %@ complete"),
                                  label, "\(done)", "\(total)"))
        }
        try Task.checkCancellation()
        await report(0, ranges.count)
        // A pair only returns to the task group after both turns. Count each
        // validated answer as it settles, including while its sibling is running.
        enum Update { case split, completed }
        let completions = AsyncStream<Update>.makeStream()
        let nextID = Mutex(ranges.count)
        defer { completions.continuation.finish() }
        async let reporting: Void = {
            var done = 0
            var total = ranges.count
            for await update in completions.stream {
                switch update {
                case .completed: done += 1
                case .split: total += 1
                }
                await report(done, total)
            }
        }()
        let completed: Preview = { clip in
            preview?(clip)
            if clip.isFinal { completions.continuation.yield(.completed) }
        }
        let readClip: @Sendable (Int, Range<Double>, Int) async throws -> TranscriptClip = { index, range, attempt in
            try Task.checkCancellation()
            let file = scratch.appending(path: UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: file) }
            try AudioFiles.mix([url], start: range.lowerBound, duration: range.upperBound - range.lowerBound, to: file)
            var onDelta: ModelClient.AnswerDelta?
            if let preview, parallel {
                let stream = Mutex(TranscriptStream())
                onDelta = { delta in
                    if let lines = stream.withLock({ $0.append(delta, range: range, index: index,
                                                               referenceCount: mine ? 0 : references.count) }) {
                        preview(TranscriptClip(track: track, index: index, lines: lines, isFinal: false, attempt: attempt))
                    }
                }
            }
            let batch = try await recognize(file, range: range, clip: index, preserveWords: true,
                                            useReferences: !mine, onDelta: onDelta)
            let lines = mine ? batch.lines.map { VoiceLine(start: $0.start, end: $0.end, text: $0.text, speakerID: 1) } : batch.lines
            return TranscriptClip(track: track, index: index, lines: lines, isFinal: true, words: batch.words,
                                  start: range.lowerBound, attempt: attempt)
        }
        let recovery = ClipRecovery(track: track, plan: plan, transcriptionLimits: transcriptionLimits,
                                    preview: preview, readClip: readClip, completed: completed, split: {
            completions.continuation.yield(.split)
            return nextID.withLock { id in
                defer { id += 1 }
                return id
            }
        })
        let readGroup: @Sendable (Int) async throws -> [TranscriptClip] = { index in
            if paired, index + 1 < ranges.count, let pairRequest {
                let saved = Mutex<[TranscriptClip]>([])
                do {
                    return try await readPair(track, url: url, ranges: ranges, first: index, mine: mine,
                                              scratch: scratch, request: pairRequest, preview: preview) { clip in
                        saved.withLock { $0.append(clip) }
                        completed(clip)
                    }
                } catch let error as ModelError where error.canSplitAudio {
                    let prior = saved.withLock { $0 }
                    guard prior.count < 2 else { throw error }
                    var result = prior
                    if prior.isEmpty {
                        result = try await recovery.independent(index, ranges[index], rejected: error)
                    }
                    // Turn two can exceed the cumulative budget even when it
                    // fits on its own. Start fresh without replaying turn one.
                    let splitImmediately = !prior.isEmpty && error == .outputLimit
                    preview?(TranscriptClip(track: track, index: index + 1, lines: [], isFinal: false, attempt: 1))
                    return try await result + recovery.independent(index + 1, ranges[index + 1], attempt: 1,
                                                          rejected: splitImmediately ? error : nil)
                }
            }
            return try await recovery.independent(index, ranges[index])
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
            return results.sorted { $0.start < $1.start }
        }
        completions.continuation.finish()
        await reporting
        try Task.checkCancellation()
        return sorted
    }
}

private extension ModelError {
    var canSplitAudio: Bool {
        switch self {
        case .audioDuration, .audioTooLarge, .http(413), .contextExceeded, .outputLimit, .clipCompression: true
        default: false
        }
    }
}

private struct ClipRecovery: Sendable {
    let track: AudioTrack
    let plan: TranscriptionPlan
    let transcriptionLimits: TranscriptionLimits
    let preview: NotebookIntelligence.Preview?
    let readClip: @Sendable (Int, Range<Double>, Int) async throws -> TranscriptClip
    let completed: NotebookIntelligence.Preview
    let split: @Sendable () -> Int

    // A retry stays in the failed job's slot. Existing siblings keep their
    // identities, so a late delta can never replace another clip's preview.
    func independent(_ index: Int, _ range: Range<Double>, attempt: Int = 0,
                               rejected: ModelError? = nil) async throws -> [TranscriptClip] {
        try Task.checkCancellation()
        do {
            if let rejected { throw rejected }
            let clip = try await readClip(index, range, attempt)
            completed(clip)
            return [clip]
        } catch {
            guard let error = error as? ModelError, error.canSplitAudio else { throw error }
            try Task.checkCancellation()
            let seconds = range.upperBound - range.lowerBound
            guard seconds >= 10 else { throw error }
            let mid = TranscriptionPlan.frame(range.lowerBound + seconds / 2)
            let rightID = split()
            preview?(TranscriptClip(track: track, index: index, lines: [], isFinal: false, attempt: attempt + 1))
            let left = try await independent(index, range.lowerBound..<mid, attempt: attempt + 1)
            let right = try await independent(rightID, mid..<range.upperBound)
            if plan.automatic && error != .clipCompression && left.count == 1 && right.count == 1 {
                await transcriptionLimits.verified(plan.key, seconds: seconds / 2)
            }
            return left + right
        }
    }
}
