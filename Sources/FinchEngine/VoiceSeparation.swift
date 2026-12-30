import Foundation

extension SpeakerRecognition {
    /// All thresholds apply to the selected, self-excluded bank. No meeting
    /// labels, old decisions or unselected contacts enter the risk estimate.
    enum Separation {
        struct Score {
            let a: Float
            let b: Float
            var joint: Float { (a + b) / 2 }
            var plausible: Bool { a >= 0.45 && b >= 0.40 }
        }

        static func score(_ q: Pair, _ samples: [Pair]) -> Score? {
            func top(_ select: (Pair) -> [Float]) -> Float? {
                let values = samples.compactMap { VoiceQuality.cosine(select(q), select($0)) }
                    .sorted(by: >).prefix(3)
                return values.isEmpty ? nil : values.reduce(0,+) / Float(values.count)
            }
            guard let a = top({ $0.first }), let b = top({ $0.second }) else { return nil }
            return Score(a: a, b: b)
        }

        /// Check both directions so a large library cannot hide a close
        /// competitor with only a few references. Require both models.
        static func proximity(_ lhs: [Pair], _ rhs: [Pair]) -> Float {
            func direction(_ x: [Pair], _ y: [Pair]) -> Float {
                let scores = x.compactMap { score($0, y) }
                guard !scores.isEmpty else { return 0 }
                return scores.reduce(Float(0)) { $0 + min($1.a, $1.b) } / Float(scores.count)
            }
            return max(direction(lhs, rhs), direction(rhs, lhs))
        }

        static func originalSource(_ record: KnownVoice.Evidence, timelines: [UUID: RecordingEdit]) -> UUID? {
            guard let timeline = timelines[record.source] else { return record.source }
            let matches = timeline.pieces.filter {
                $0.tracks.contains(record.track) && $0.start <= record.start && record.start + record.seconds <= $0.end
            }
            return matches.count == 1 ? matches.first?.source : nil
        }

        // Per resolve call. Only the unfiltered bank is cacheable. A query
        // that excludes any reference uses a fresh cache for its two paths.
        final class Cache {
            private var values: [Set<String>: Float] = [:]
            func risk(_ a: String, _ b: String, _ lhs: [Pair], _ rhs: [Pair]) -> Float {
                let key: Set<String> = [a,b]
                if let value = values[key] { return value }
                let value = min(1, max(0, (proximity(lhs, rhs) - 0.34) / 0.14))
                values[key] = value
                return value
            }
        }

        static func winner(_ query: Pair, bank: [String: [Pair]], duration: Double,
                           strong: Bool, sources: [String: Set<UUID>], cache: Cache = Cache()) -> String? {
            guard let id = MeetingVoiceIndex.decision(query, bank: bank, duration: duration,
                                                       shortTurn: strong).winner,
                  let refs = bank[id], let own = score(query, refs) else { return nil }
            for (other, samples) in bank where other != id {
                guard let rival = score(query, samples) else { return nil }
                let da = own.a - rival.a, db = own.b - rival.b
                // Well separated queries already clear even the strictest margins.
                if da >= 0.22 && db >= 0.20 && own.a >= 0.58 && own.b >= 0.52 { continue }
                let risk = cache.risk(id, other, refs, samples)
                guard risk > 0 else { continue }
                let limited = (sources[id]?.count ?? 0) < 2
                let margin: Float = limited ? 0.10 : 0.07
                guard da >= 0.12 + margin * risk, db >= 0.10 + margin * risk,
                      own.a >= 0.48 + 0.10 * risk, own.b >= 0.40 + 0.12 * risk else { return nil }
            }
            // Do not let one isolated, possibly mislabeled enrollment carry
            // a large profile without a second supporting sample.
            if refs.count >= 3 {
                let support = refs.lazy.filter { score(query, [$0])?.plausible == true }.prefix(2)
                guard support.count == 2 else { return nil }
            }
            return id
        }

        // Accept a near miss only when both encoders agree on BOTH inputs,
        // and at least two independent recordings support the same identity.
        static func corroborated(_ raw: Pair, _ processed: Pair, bank: [String: [Pair]],
                                 recordings: [String: [UUID: [Pair]]], cache: Cache) -> String? {
            guard bank.count > 1 else { return nil }
            let first = bank.compactMapValues { score(raw, $0) }
            let second = bank.compactMapValues { score(processed, $0) }
            guard first.count == bank.count, second.count == bank.count,
                  let id = first.max(by: { $0.value.joint < $1.value.joint })?.key,
                  let a = first[id], let b = second[id], let own = bank[id],
                  let groups = recordings[id], groups.count >= 2,
                  min(a.a,b.a) >= 0.52, min(a.b,b.b) >= 0.48,
                  max(a.joint,b.joint) >= 0.59 else { return nil }
            for (other, refs) in bank where other != id {
                guard let x = first[other], let y = second[other] else { return nil }
                let risk = cache.risk(id, other, own, refs)
                let gap = 0.075 + 0.075 * risk
                guard min(a.a - x.a, b.a - y.a) >= gap,
                      min(a.b - x.b, b.b - y.b) >= gap - 0.01,
                      min(a.joint - x.joint, b.joint - y.joint) >= 0.11 + 0.055 * risk else { return nil }
            }
            let support = groups.values.lazy.filter { refs in
                refs.contains { ref in
                    score(raw, [ref])?.plausible == true && score(processed, [ref])?.plausible == true
                }
            }.prefix(2)
            return support.count == 2 ? id : nil
        }
    }
}

extension VoiceQuality {
    @concurrent public static func checkSamples(_ person: KnownVoice, in directory: [KnownVoice]) async -> Set<Int> {
        anomalies(person, in: directory)
    }

    /// Leave each clip out. Distinguish a different recording environment
    /// from a likely label conflict by requiring evidence from both encoders.
    public static func anomalies(_ person: KnownVoice, in directory: [KnownVoice]) -> Set<Int> {
        typealias Pair = MeetingVoiceIndex.Pair
        typealias Check = SpeakerRecognition.Separation
        func pair(_ item: KnownVoice.Evidence) -> Pair? {
            guard item.ready, let a = item.primary, let b = item.verifier else { return nil }
            return Pair(first: a, second: b)
        }
        let items = person.evidence ?? [:]
        let rivals = directory.filter { $0.id != person.id }.map { ($0.evidence ?? [:]).values.compactMap(pair) }
        var result = Set<Int>()
        for (i, item) in items {
            if item.condition == .clipped || item.condition == .unusable { result.insert(i) }
            guard let query = pair(item) else { continue }
            let others = items.filter { k, r in
                k != i && item.line != r.line &&
                (item.source != r.source || item.track != r.track ||
                 item.start + item.seconds <= r.start || r.start + r.seconds <= item.start)
            }.values.compactMap(pair)
            guard let own = Check.score(query, others) else { continue }
            let conflict = rivals.contains { refs in
                guard let rival = Check.score(query, refs) else { return false }
                return rival.plausible && rival.a > own.a + 0.04 && rival.b > own.b + 0.04
            }
            if conflict || (others.count >= 2 && own.a < 0.32 && own.b < 0.30) { result.insert(i) }
        }
        return result
    }
}
