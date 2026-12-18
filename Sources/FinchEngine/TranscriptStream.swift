import Foundation
import Synchronization

/// One clip replaces its own provisional lines. The final response always wins.
public struct TranscriptClip: Sendable, Codable {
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

    func transcribeTrack(_ track: AudioTrack, url: URL, checkpoint: TranscriptCheckpoint, plan: TranscriptionPlan, continuePairs: Bool = false,
                         mine: Bool, scratch: URL,
                         preview: Preview?, progress: Progress) async throws -> ClipFailure? {
        let layout = checkpoint.track(track)
        let ranges = layout.slots.map(\.range)
        let parallel = supportsTranscriptPreview
        let paired = continuePairs && parallel && config.provider == .codex && pairRequest != nil && layout.initialCount == ranges.count &&
            zip(ranges, ranges.dropFirst()).allSatisfy { $1.upperBound - $0.lowerBound <= plan.conversationBudget }
        let window = parallel ? ModelClient.codexSessionLimit : 1
        let label = NSLocalizedString(track.rawValue, comment: "")
        @Sendable func report(_ done: Int, _ total: Int, _ failures: Int) async {
            let text = String(format: String(localized: "Transcribing %@ · %@ of %@ complete"), label, "\(done)", "\(total)")
            let suffix = failures == 0 ? "" : String(format: String(localized: " · %@ failed"), "\(failures)")
            await progress(text + suffix)
        }
        try Task.checkCancellation()
        let cached = layout.finished
        for clip in cached { preview?(clip) }
        await report(cached.count, ranges.count, 0)
        // A pair only returns to the task group after both turns. Count each
        // validated answer as it settles, including while its sibling is running.
        enum Update { case split, completed, failed }
        let completions = AsyncStream<Update>.makeStream()
        defer { completions.continuation.finish() }
        async let reporting: Void = {
            var done = cached.count
            var total = ranges.count
            var failed = 0
            for await update in completions.stream {
                switch update {
                case .completed: done += 1
                case .split: total += 1
                case .failed: failed += 1
                }
                await report(done, total, failed)
            }
        }()
        let completed: @Sendable (TranscriptClip) throws -> Void = { clip in
            try checkpoint.accept(clip)
            preview?(clip)
            completions.continuation.yield(.completed)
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
        var jobs: [ClipJob] = []
        var cursor = 0
        while cursor < ranges.count {
            defer { cursor += 1 }
            guard layout.slots[cursor].result == nil else { continue }
            let pair = paired && cursor.isMultiple(of: 2) && cursor + 1 < ranges.count &&
                layout.slots[cursor + 1].result == nil
            jobs.append(ClipJob(index: cursor, range: ranges[cursor], pair: pair))
            if pair { cursor += 1 }
        }
        let execute: @Sendable (ClipJob) async throws -> ClipFailure? = { job in
            let index = job.index
            var context = [ModelRequest.Clip(track.rawValue, job.range)]
            if job.pair { context.append(.init(track.rawValue, ranges[index + 1])) }
            let observer = ModelRequest.observe
            let receipt = Mutex<ModelRequest?>(nil)
            let capture: @Sendable (ModelRequest) -> Void = { value in
                if !value.running { receipt.withLock { $0 = value } }
                observer?(value)
            }
            do {
                try await ModelRequest.$observe.withValue(observer == nil ? nil : capture) {
                    try await ModelRequest.$clips.withValue(context) {
                        if job.pair, let pairRequest {
                            _ = try await readPair(track, url: url, ranges: ranges, first: index, mine: mine,
                                                   scratch: scratch, request: pairRequest, preview: preview, completed: completed)
                        } else {
                            try completed(try await readClip(index, job.range, job.attempt))
                        }
                    }
                }
                return nil
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || error is TranscriptRecoveryError { throw error }
                let second = job.pair && checkpoint.track(track).slots[index].result != nil
                if let last = receipt.withLock({ $0 }), last.error == nil,
                   last.clip?.range == (second ? ranges[index + 1] : job.range) {
                    observer?(last.rejectedTranscript())
                }
                return ClipFailure(job: job, second: second, error: error)
            }
        }
        // A clip-level failure is a result, not cancellation of the task group.
        // Only explicit cancellation and checkpoint I/O errors abort siblings.
        let failure = try await withThrowingTaskGroup(of: ClipFailure?.self) { group in
            var queue = Array(jobs.reversed())
            var firstFailure: ClipFailure?
            var inflight = 0
            var learned: Double?
            while !queue.isEmpty || inflight > 0 {
                try Task.checkCancellation()
                while inflight < window, let job = queue.popLast() {
                    group.addTask { try await execute(job) }
                    inflight += 1
                }
                guard inflight > 0 else { break }
                inflight -= 1
                guard let finished = try await group.next(), let failure = finished else { continue }
                try Task.checkCancellation()
                let job = failure.job
                let index = job.index + (failure.second ? 1 : 0)
                let range = failure.second ? ranges[index] : job.range
                let length = range.upperBound - range.lowerBound
                let error = failure.error as? ModelError
                let attempt = job.attempt + 1
                preview?(TranscriptClip(track: track, index: index, lines: [], isFinal: false, attempt: attempt))
                if failure.stopsScheduling {
                    // Keep receiving already-paid responses, but don't feed a rate-limited queue.
                    queue.removeAll()
                    firstFailure = failure
                }
                if firstFailure?.stopsScheduling != true {
                    if job.pair && !failure.second {
                        queue.append(ClipJob(index: index + 1, range: ranges[index + 1]))
                    }
                    if error?.canSplitAudio == true {
                        if failure.second && error != .outputLimit {
                            // History can exhaust the cumulative limit. Retry just turn two in a new context.
                            queue.append(ClipJob(index: index, range: range, attempt: attempt))
                            continue
                        }
                        if length >= 10 {
                            let mid = TranscriptionPlan.frame(range.lowerBound + length / 2)
                            let right = try checkpoint.split(track: track, index: index, at: mid)
                            completions.continuation.yield(.split)
                            queue.append(ClipJob(index: right, range: mid..<range.upperBound))
                            queue.append(ClipJob(index: index, range: range.lowerBound..<mid, attempt: attempt))
                            if error != .clipCompression { learned = min(learned ?? length, length / 2) }
                            continue
                        }
                    }
                }
                // Ambiguous disconnects can still be billable. Offer shorter
                // clips on explicit retry without silently replaying anything.
                if length >= 60 && failure.canShorten {
                    try checkpoint.allowShorterRetry(track: track, index: index)
                }
                completions.continuation.yield(.failed)
                firstFailure = firstFailure ?? failure
            }
            try Task.checkCancellation()
            if firstFailure == nil, let learned, plan.automatic {
                await transcriptionLimits.verified(plan.key, seconds: learned)
            }
            return firstFailure
        }
        completions.continuation.finish()
        await reporting
        try Task.checkCancellation()
        return failure
    }
}

struct ClipJob: Sendable {
    let index: Int
    let range: Range<Double>
    var pair = false
    var attempt = 0
}

struct ClipFailure: Sendable {
    let job: ClipJob
    let second: Bool
    let error: Error

    var stopsScheduling: Bool {
        guard let provider = error as? ModelError else { return error as? IntelligenceFailure == .privacy }
        return switch provider {
        case .invalidKey, .apiBalance, .http(401), .http(403), .http(429), .missingModel, .audioUnsupported,
             .invalidEndpoint, .codexLogin, .codexIsolation, .codexSignature, .codexUnavailable, .codexModel:
            true
        default: false
        }
    }

    var canShorten: Bool {
        guard let provider = error as? ModelError else { return error as? IntelligenceFailure == .invalidSummary }
        return switch provider {
        case .invalidResponse, .incomplete, .network, .timedOut, .noText, .serviceUnavailable, .http(500...599), .http(408): true
        default: false
        }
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
