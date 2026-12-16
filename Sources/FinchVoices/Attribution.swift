import Foundation

extension VoiceAnalysis {
    /// Preserve ASR boundaries and order. Feed word timings when available, then group
    /// the result. A phrase without finer timestamps is never split by guessing word times.
    public func attribute(_ text: [VoiceText]) -> [VoiceLine] {
        let timeline = VoiceTimeline(turns)
        return text.map { timeline.attribute($0) }
    }

    /// Recompute an enrollment after reopening a meeting, without persisting
    /// embeddings for speakers who have never agreed to be remembered.
    public func enrollmentVector(for phrases: [VoiceText]) -> [Float]? {
        speakerForEnrollment(in: phrases)?.embedding
    }

    public func speakerForEnrollment(in phrases: [VoiceText]) -> VoiceSpeaker? {
        guard let id = VoiceTimeline(turns).enrollmentSpeaker(in: phrases) else { return nil }
        return speakers.first { $0.id == id }
    }
}

/// Turns can be nested and unsorted. Split the timeline only at actual turn boundaries
/// so overlapping turns from the same speaker never count as two people or twice the audio.
struct VoiceTimeline {
    private struct Event {
        let time: Double
        let speaker: Int
        let delta: Int
    }

    private struct Interval {
        let start: Double
        let end: Double
        let solo: Int?
    }

    private var intervals: [Interval] = []
    private(set) var soloSeconds: [Int: Double] = [:]

    init(_ turns: [VoiceTurn]) {
        var events: [Event] = []
        for turn in turns where turn.start.isFinite && turn.end.isFinite && turn.end > turn.start {
            events.append(Event(time: turn.start, speaker: turn.speakerID, delta: 1))
            events.append(Event(time: turn.end, speaker: turn.speakerID, delta: -1))
        }
        events.sort { $0.time < $1.time }
        var active: [Int: Int] = [:]
        var start = 0.0
        for event in events {
            if !active.isEmpty, event.time > start {
                let solo = active.count == 1 ? active.keys.first : nil
                intervals.append(Interval(start: start, end: event.time, solo: solo))
                if let solo { soloSeconds[solo, default: 0] += event.time - start }
            }
            active[event.speaker, default: 0] += event.delta
            if active[event.speaker] == 0 { active.removeValue(forKey: event.speaker) }
            start = event.time
        }
    }

    /// Count each second of selected audio once. Ignore simultaneous voices
    /// and refuse ambiguous selections, including a mistaken speaker merge.
    func enrollmentSpeaker(in phrases: [VoiceText]) -> Int? {
        let valid = phrases.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
        var previousEnd = 0.0
        var solo = 0.0
        var speaker: Int?
        for phrase in valid.sorted(by: { $0.start < $1.start }) {
            let start = max(phrase.start, previousEnd)
            guard phrase.end > start else { continue }
            previousEnd = phrase.end
            for span in intervals[firstEnding(after: start)...] {
                guard span.start < phrase.end else { break }
                guard let id = span.solo else { continue }
                if let speaker, id != speaker { return nil }
                speaker = id
                solo += min(span.end, phrase.end) - max(span.start, start)
            }
        }
        return solo >= VoiceMatcher.minimumSoloSeconds ? speaker : nil
    }

    func attribute(_ item: VoiceText) -> VoiceLine {
        var solo: [Int: Double] = [:]
        var speech = 0.0
        var overlap = false
        if item.start.isFinite, item.end.isFinite, item.end > item.start {
            for span in intervals[firstEnding(after: item.start)...] {
                guard span.start < item.end else { break }
                let duration = min(span.end, item.end) - max(span.start, item.start)
                speech += duration
                if let id = span.solo {
                    solo[id, default: 0] += duration
                } else {
                    overlap = true
                }
            }
        }

        // A sliver of adjacent speech or an even handover does not identify a speaker.
        let speaker = solo.first { $0.value >= 0.6 * speech && $0.value >= 0.3 * (item.end - item.start) }
        return VoiceLine(
            start: item.start, end: item.end, text: item.text, speakerID: speaker?.key, overlap: overlap)
    }

    /// Count the union of the model speaker's intervals. Silence, overlapping
    /// voices and duplicate timestamps cannot increase the winning vote.
    func dominantVoice(in phrases: [VoiceLine]) -> Int? {
        var previousEnd = 0.0
        var duration = 0.0
        var votes: [Int: Double] = [:]
        for phrase in phrases.sorted(by: { $0.start < $1.start }) where !phrase.overlap {
            let start = max(phrase.start, previousEnd)
            guard phrase.start.isFinite, phrase.end.isFinite, phrase.end > start else { continue }
            previousEnd = phrase.end
            duration += phrase.end - start
            for span in intervals[firstEnding(after: start)...] {
                guard span.start < phrase.end else { break }
                if let id = span.solo {
                    votes[id, default: 0] += min(span.end, phrase.end) - max(span.start, start)
                }
            }
        }
        let total = votes.values.reduce(0, +)
        guard let best = votes.max(by: { $0.value < $1.value }),
              best.value >= VoiceMatcher.minimumSoloSeconds,
              best.value >= 0.8 * total, best.value >= 0.4 * duration else { return nil }
        return best.key
    }

    private func firstEnding(after time: Double) -> Int {
        var low = 0
        var high = intervals.count
        while low < high {
            let middle = low + (high - low) / 2
            if intervals[middle].end <= time {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}

extension VoiceLine {
    /// Join adjacent words on the same track into readable lines without crossing speaker changes.
    public static func grouped(_ lines: [VoiceLine]) -> [VoiceLine] {
        var result: [VoiceLine] = []
        for line in lines {
            guard let last = result.last, last.speakerID == line.speakerID,
                line.start >= last.start, line.start - last.end < 0.9,
                line.end - last.start < 15, last.text.count < 150,
                line.modelClip == last.modelClip, last.text.last.map({ !".?!…。？！".contains($0) }) == true
            else {
                result.append(line)
                continue
            }
            let adjacentHan = last.text.unicodeScalars.last?.properties.isIdeographic == true
                && line.text.unicodeScalars.first?.properties.isIdeographic == true
            let punctuation = line.text.first.map { ",.!?:;…，。！？：；、）】”".contains($0) } == true
            let separator = adjacentHan || punctuation ? "" : " "
            result[result.count - 1] = VoiceLine(
                start: last.start, end: max(last.end, line.end), text: last.text + separator + line.text,
                speakerID: last.speakerID, overlap: last.overlap || line.overlap, modelClip: last.modelClip)
        }
        return result
    }

    /// Apply to grouped phrases on a common clock. Keep short acknowledgments, partial
    /// matches and later repetitions. Only discard a close, near-synchronous copy.
    public static func removingEcho(microphone: [VoiceLine], remote: [VoiceLine]) -> [VoiceLine] {
        func key(_ line: VoiceLine) -> String? {
            let words = line.text.lowercased().split { !$0.isLetter && !$0.isNumber }
            guard words.count >= 3 else { return nil }
            let key = words.joined(separator: " ")
            return key.count >= 12 ? key : nil
        }

        var references: [String: [VoiceLine]] = [:]
        for line in remote {
            if let key = key(line) { references[key, default: []].append(line) }
        }
        return microphone.filter { line in
            guard let key = key(line), let candidates = references[key] else { return true }
            return !candidates.contains { candidate in
                let common = min(candidate.end, line.end) - max(candidate.start, line.start)
                let longer = max(candidate.end - candidate.start, line.end - line.start)
                return longer > 0 && common >= 0.7 * longer
                    && (-0.15...0.65).contains(line.start - candidate.start)
            }
        }
    }
}
