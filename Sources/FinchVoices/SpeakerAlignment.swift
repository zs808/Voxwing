import Foundation

extension VoiceAnalysis {
    /// Input IDs are unique across model clips. Match each label as a group
    /// against the full track. A local cluster cannot erase a speaker change
    /// within a clip, even if it covers the majority of both speakers' words.
    public func speakerLinks(_ lines: [VoiceLine], profiles: [VoiceProfile] = []) -> [Int: Int] {
        let timeline = VoiceTimeline(turns)
        let groups = Dictionary(grouping: lines, by: \.speakerID)
        var claims: [Int: [Int: Set<Int>]] = [:]
        var links: [Int: Int] = [:]
        for (key, phrases) in groups {
            guard let label = key, let voice = timeline.dominantVoice(in: phrases) else { continue }
            links[label] = voice
            for row in phrases {
                if let clip = row.modelClip {
                    claims[voice, default: [:]][clip, default: []].insert(label)
                }
            }
        }
        for clips in claims.values {
            for labels in clips.values where labels.count > 1 {
                for label in labels { links[label] = nil }
            }
        }
        // One person can produce multiple local clusters. Use the embeddings
        // already computed for this track, never display names or model labels.
        let linked = Set(links.values)
        let aliases = VoiceMatcher.aliases(speakers.filter { linked.contains($0.id) }, profiles: profiles)
        if aliases.isEmpty { return links }
        let ordered = turns.sorted { $0.start < $1.start }
        for group in aliases {
            let ids = Set(group)
            var seen = Set<Int>()
            var conflict = false
            for id in group {
                for clip in (claims[id] ?? [:]).keys where !seen.insert(clip).inserted { conflict = true }
            }
            guard !conflict, let target = group.first else { continue }
            var last: VoiceTurn?
            for turn in ordered where ids.contains(turn.speakerID) {
                if let last, last.speakerID != turn.speakerID && turn.start < last.end {
                    conflict = true
                    break
                }
                if turn.end > (last?.end ?? 0) { last = turn }
            }
            if !conflict { links = links.mapValues { ids.contains($0) ? target : $0 } }
        }
        return links
    }

    /// Positive IDs belong to the local track, negative IDs retain unlinked
    /// model speakers. Untagged ASR still uses normal phrase attribution.
    public func alignModelLines(_ original: [VoiceLine], attributed: [VoiceLine],
                                profiles: [VoiceProfile] = []) -> [VoiceLine] {
        guard original.count == attributed.count else { return original }
        let tagged = original.filter { $0.modelClip != nil }
        let links = tagged.isEmpty ? [:] : speakerLinks(tagged, profiles: profiles)
        return zip(original, attributed).map { source, local in
            let matched = source.modelClip == nil ? local.speakerID : source.speakerID.flatMap { links[$0] }
            return VoiceLine(start: source.start, end: source.end, text: source.text,
                             speakerID: matched ?? source.speakerID.map { -$0 },
                             overlap: local.overlap || source.overlap, modelClip: source.modelClip)
        }
    }
}
