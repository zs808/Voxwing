import Foundation

public enum VoiceQuality {
    public static func cosine(_ a: [Float], _ b: [Float]) -> Float? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var dot: Float = 0, x: Float = 0, y: Float = 0
        for i in a.indices { dot += a[i] * b[i]; x += a[i] * a[i]; y += b[i] * b[i] }
        guard x > 0, y > 0, (dot / sqrt(x * y)).isFinite else { return nil }
        return min(1, max(-1, dot / sqrt(x * y)))
    }

    public struct Summary: Sendable {
        public let score: Int
        public let distinct: Int
        public let meetings: Int
        public let confirmed: Int
        public let agreement: [Float?]
        public let rival: [Float?]
        public let needsReview: Bool
        public var advice: String {
            if needsReview { return String(localized: "Check inconsistent clips first") }
            if confirmed == 0 { return String(localized: "Confirm a playable solo clip") }
            if distinct < 3 { return String(localized: "Add a different clear sample") }
            if meetings < 2 { return String(localized: "Try a second meeting") }
            if score < 80 { return String(localized: "Add a sample in different conditions") }
            return String(localized: "Enough for now")
        }
    }

    /// A coverage checklist, not a probability. Count only independent, explicitly
    /// enrolled samples. Learned corrections never inflate this measure.
    public static func assess(_ person: KnownVoice, in directory: [KnownVoice]) -> Summary {
        let samples = person.samples
        let others = directory.filter { $0.id != person.id }.flatMap(\.samples)
        var unique: [Int] = [], sessions: Set<UUID> = []
        var consistency: [Float?] = [], competitor: [Float?] = []
        var count = 0, flagged = false
        for i in samples.indices {
            let item = person.evidence?[i]
            let selfScores = samples.indices.filter { $0 != i }.compactMap { cosine(samples[i], samples[$0]) }.sorted()
            let own = selfScores.isEmpty ? nil : selfScores[selfScores.count / 2]
            let other = others.compactMap { cosine(samples[i], $0) }.max()
            consistency.append(own)
            competitor.append(other)
            let suspect = (own ?? 1) < 0.4 || (own != nil && (own ?? 0) - (other ?? -1) < 0.08)
            flagged = flagged || suspect
            guard !suspect, cosine(samples[i], samples[i]) != nil else { continue }
            let duplicate = unique.contains { j in
                let prior = person.evidence?[j]
                return (cosine(samples[i], samples[j]) ?? -1) > 0.98 ||
                    (item != nil && prior?.source == item?.source && prior?.line == item?.line)
            }
            guard !duplicate else { continue }
            unique.append(i)
            if let item {
                sessions.insert(item.source)
                if item.ready { count += 1 }
            }
        }
        // Show the same comparisons for learned clips, without counting them
        // as additional independent meetings or original samples.
        for correction in person.corrections ?? [] {
            let own = samples.compactMap { cosine(correction.vector, $0) }.sorted()
            consistency.append(own.isEmpty ? nil : own[own.count / 2])
            competitor.append(others.compactMap { cosine(correction.vector, $0) }.max())
        }
        let coverage = min(3, unique.count) * 10 + min(2, sessions.count) * 10
        let quality = (unique.count > 1 && !flagged ? 20 : 0) +
            (!flagged && unique.count > 1 && competitor.prefix(samples.count).contains(where: { $0 != nil }) ? 10 : 0)
        let ready = count + (count == 0 && person.referenceMP3 != nil ? 1 : 0)
        let score = coverage + quality + min(2, ready) * 10
        return Summary(score: score, distinct: unique.count, meetings: sessions.count, confirmed: ready,
                       agreement: consistency, rival: competitor, needsReview: flagged)
    }

    public struct Rank: Sendable {
        public let score: Int
        public let issue: Bool
        public let duplicate: Bool
        public var reason: String {
            if issue { return String(localized: "Check speaker") }
            if duplicate { return String(localized: "Similar sample") }
            return String(localized: "Clear speech")
        }
    }

    /// Prefer audible solo speech, good level, a consistent identity and new
    /// acoustic evidence. Treat ambiguous candidates as reviewable, never delete them.
    public static func rank(_ audio: [Float], embedding: [Float]?, contact: KnownVoice?,
                            directory: [KnownVoice], source: UUID, line: UUID) -> Rank {
        guard !audio.isEmpty else { return Rank(score: 0, issue: true, duplicate: false) }
        let rms = sqrt(audio.reduce(Float(0)) { $0 + $1 * $1 } / Float(audio.count))
        let clipped = audio.count { abs($0) >= 0.995 }
        var active = 0
        for start in stride(from: 0, to: audio.count, by: 1600) {
            let frame = audio[start..<min(start+1600, audio.count)]
            if frame.reduce(Float(0), { $0 + $1 * $1 }) > Float(frame.count) * max(0.000001, rms*rms*0.08) { active += 1 }
        }
        let activity = min(25, active * 1600 * 25 / audio.count)
        let own = contact?.evidence?.values.compactMap { cosine($0.primary ?? [], embedding ?? []) }.max()
        let other = directory.filter { $0.id != contact?.id }.compactMap { person in
            person.evidence?.values.compactMap { cosine($0.primary ?? [], embedding ?? []) }.max()
        }.max()
        let repeated = (own ?? -1) > 0.95 || contact?.evidence?.values.contains { $0.source == source && $0.line == line } == true
        let conflict = own.map { $0 < 0.32 || $0 - (other ?? -1) < 0.08 } ?? ((other ?? -1) > 0.6)
        let issue = conflict || !rms.isFinite || rms < 0.002 || clipped > audio.count / 100 || activity < 10
        let duration = min(25, audio.count / 4480)
        let level = rms.isFinite ? Int(min(20, rms * 700)) : 0
        let diversity = contact?.evidence?.values.contains(where: { $0.source == source }) == true ? 0 : 10
        let total = duration + activity + level + diversity + (own == nil ? 10 : 20)
        return Rank(score: max(0, total - (issue ? 55 : 0) - (repeated ? 35 : 0)), issue: issue, duplicate: repeated)
    }
}
