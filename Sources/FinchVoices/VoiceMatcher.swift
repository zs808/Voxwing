import Foundation

/// Identification is deliberately conservative. These cutoffs are heuristics for
/// labeling a transcript, never an identity or authentication guarantee.
public enum VoiceMatcher {
    static let minimumSoloSeconds = 3.0
    static let minimumCosine: Float = 0.78
    static let minimumLead: Float = 0.10

    /// Score a small group of reviewed clips. Unlike whole-track clustering,
    /// multiple anonymous labels can legitimately refer to the same contact.
    public static func matchSamples(_ samples: [[Float]], profiles: [VoiceProfile]) -> (id: UUID, score: Float)? {
        guard let query = pooled(samples) else { return nil }
        let candidates = Dictionary(grouping: profiles, by: \.id).compactMap { id, samples -> (UUID, Float)? in
            guard let center = pooled(samples.map(\.embedding)) else { return nil }
            return (id, cosine(query, center))
        }.sorted { $0.1 > $1.1 }
        guard let best = candidates.first, best.1 >= 0.65 else { return nil }
        if candidates.count > 1 && best.1 - candidates[1].1 < minimumLead { return nil }
        return best
    }

    public static func pooled(_ samples: [[Float]]) -> [Float]? {
        consensus(samples)?.center
    }

    /// Check every new observation against the original enrollment, never
    /// against our own predictions. Reject a plausible competing contact.
    public static func correction(_ samples: [[Float]], for id: UUID, originals: [VoiceProfile]) -> [Float]? {
        let byID = Dictionary(grouping: originals, by: \.id)
        guard let original = byID[id], let anchor = pooled(original.map(\.embedding)),
              let accepted = consensus(samples) else { return nil }
        let query = accepted.center
        let score = cosine(query, anchor)
        guard score >= (accepted.indices.count > 1 ? 0.45 : 0.65) else { return nil }
        for (other, profiles) in byID where other != id {
            guard let center = pooled(profiles.map(\.embedding)) else { continue }
            if score - cosine(query, center) < minimumLead { return nil }
        }
        return query
    }

    /// Only expand local name suggestions. A short montage or a learned
    /// template must never independently assign or replace an identity.
    public static func identify(_ samples: [[Float]], supplemental: [[Float]], enrolled: [VoiceProfile],
                                profiles: [VoiceProfile]) -> (id: UUID, score: Float)? {
        guard let primary = pooled(samples) else { return nil }
        let original = matchSamples(samples, profiles: enrolled)
        let learned = matchSamples(samples, profiles: profiles)
        if let original {
            if let learned, learned.id != original.id { return nil }
            return original
        }
        // New suggestions need a clear lead against the original directory
        // even before adding the shorter turns or corrections.
        let centers = Dictionary(grouping: enrolled, by: \.id).compactMapValues { pooled($0.map(\.embedding)) }
        let ranked = centers.map { (id: $0.key, score: cosine(primary, $0.value)) }.sorted { $0.score > $1.score }
        guard let anchor = ranked.first, anchor.score >= 0.50,
              anchor.score - (ranked.dropFirst().first?.score ?? -1) >= minimumLead else { return nil }
        if let learned {
            guard learned.id == anchor.id else { return nil }
            if learned.score >= 0.70 { return learned }
        }
        guard !supplemental.isEmpty, let group = consensus(samples + supplemental),
              group.indices.contains(where: { $0 < samples.count }),
              group.indices.contains(where: { $0 >= samples.count }),
              let combined = matchSamples([group.center], profiles: profiles),
              combined.id == anchor.id, combined.score >= 0.70 else { return nil }
        return combined
    }

    /// Only coalesce fragments if they independently clear the stronger
    /// identification threshold and also sound like each other. A directory
    /// containing just one attendee must not pull every guest into that group.
    static func aliases(_ speakers: [VoiceSpeaker], profiles: [VoiceProfile]) -> [[Int]] {
        guard !profiles.isEmpty, speakers.count > 1 else { return [] }
        var groups: [UUID: [(id: Int, vector: [Float])]] = [:]
        for speaker in speakers {
            guard let vector = speaker.embedding.flatMap(normalized),
                  let match = matchSamples([vector], profiles: profiles), match.score >= minimumCosine,
                  speaker.profileID == nil || speaker.profileID == match.id else { continue }
            groups[match.id, default: []].append((speaker.id, vector))
        }
        return groups.values.compactMap { group in
            guard group.count > 1 else { return nil }
            for (i, a) in group.enumerated() {
                if group.prefix(i).contains(where: { cosine(a.vector, $0.vector) < minimumCosine }) { return nil }
            }
            return group.map(\.id).sorted()
        }
    }

    /// Keep the association between the accepted embeddings and the actual audio clips.
    public static func consensus(_ samples: [[Float]]) -> (center: [Float], indices: [Int])? {
        let valid = samples.indices.compactMap { i in normalized(samples[i]).map { (index: i, vector: $0) } }
        guard !valid.isEmpty else { return nil }
        guard let centroid = center(valid.map(\.vector)) else { return nil }
        // One bad excerpt must not poison an otherwise consistent profile.
        guard let closest = valid.max(by: { cosine($0.vector, centroid) < cosine($1.vector, centroid) }) else { return nil }
        let agreeing = valid.filter { cosine($0.vector, closest.vector) >= 0.40 }
        guard agreeing.count * 2 > valid.count else { return nil }
        if agreeing.count == valid.count { return (centroid, agreeing.map(\.index)) }
        guard let filtered = center(agreeing.map(\.vector)) else { return nil }
        return (filtered, agreeing.map(\.index))
    }

    private static func center(_ vectors: [[Float]]) -> [Float]? {
        var sum = [Float](repeating: 0, count: 256)
        for vector in vectors {
            for i in sum.indices { sum[i] += vector[i] }
        }
        return normalized(sum)
    }

    static func speakers(
        turns: [VoiceTurn], embeddings: [Int: [Float]], profiles: [VoiceProfile],
        windows: [Int: [[Float]]] = [:]
    ) -> [VoiceSpeaker] {
        let ids = Set(turns.map(\.speakerID)).sorted()
        let duration = VoiceTimeline(turns).soloSeconds
        var vectors: [Int: [Float]] = [:]
        for id in ids where duration[id, default: 0] >= minimumSoloSeconds {
            guard let centroid = embeddings[id].flatMap(normalized),
                consistent(centroid, windows: windows[id] ?? [])
            else { continue }
            vectors[id] = centroid
        }

        // Score once in both directions. Multiple samples of one profile are
        // alternative enrollments, not competing identities.
        var scores: [Int: [UUID: Float]] = [:]
        for profile in profiles {
            guard let reference = normalized(profile.embedding) else { continue }
            for (id, vector) in vectors {
                let score = cosine(vector, reference)
                scores[id, default: [:]][profile.id] = max(score, scores[id]?[profile.id] ?? -1)
            }
        }

        return ids.map { id in
            let candidates = scores[id] ?? [:]
            guard let best = candidates.max(by: { $0.value < $1.value }) else {
                return VoiceSpeaker(id: id, embedding: vectors[id])
            }
            let closeProfile = candidates.contains {
                $0.key != best.key && best.value - $0.value < minimumLead
            }
            let closeSpeaker = scores.contains {
                $0.key != id && best.value - ($0.value[best.key] ?? -1) < minimumLead
            }
            let confident = best.value >= minimumCosine && !closeProfile && !closeSpeaker
            return VoiceSpeaker(
                id: id, embedding: vectors[id], profileID: confident ? best.key : nil, similarity: best.value)
        }
    }

    // A centroid alone can average unrelated people into a confident match.
    // Compare the windows to an actual observation closest to that centroid.
    // Discard mixed clusters before offering either enrollment or a name.
    private static func consistent(_ centroid: [Float], windows: [[Float]]) -> Bool {
        guard windows.count >= 2 else { return true }
        let samples = windows.compactMap(normalized)
        guard let reference = samples.max(by: { cosine($0, centroid) < cosine($1, centroid) }) else {
            return false
        }
        let conflicting = samples.count { cosine($0, reference) < 0.40 }
        return conflicting * 10 < samples.count
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        min(1, max(-1, zip(a, b).reduce(Float.zero) { $0 + $1.0 * $1.1 }))
    }

    private static func normalized(_ vector: [Float]) -> [Float]? {
        // Community-1's WeSpeaker output is 256-dimensional. Fail closed on
        // malformed, stale, or incompatible profile data before taking a dot product.
        guard vector.count == 256 else { return nil }
        let norm = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard norm.isFinite, norm > 1e-8 else { return nil }
        return vector.map { Float(Double($0) / norm) }
    }
}
