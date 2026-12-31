import Foundation

extension SpeakerRecognition {
    /// Greedy marginal coverage over unassigned turns. The score estimates
    /// usefulness, never a speaker label. A turn can contribute at most once.
    static func anchors(_ groups: [Prompt], readings: [Reading], rankings: [UUID: Bank.Ranking],
                        excluding: Set<UUID>, capture: ((UUID, Set<UUID>) -> Void)? = nil) throws -> [Prompt] {
        let pending = Set(groups.flatMap { $0.clips.map(\.id) })
        let usable = readings.filter { row in
            guard pending.contains(row.clip.id), let rank = rankings[row.clip.id] else { return false }
            return !rank.conflict && !rank.splitLeaders && row.verification != nil && !row.strong
                && row.length >= 2.5 && row.quality >= 60 && !excluding.contains(row.clip.id)
        }
        struct Choice {
            let row: Reading
            let names: [Candidate]
            let likely: Set<UUID>
        }
        let membership = groups.map { Set($0.clips.map(\.id)) }
        // Estimate the benefit of a label without applying it. Both paths must
        // beat every competing profile even under the leading hypothesis.
        func clears(_ a: Float, _ b: Float, _ rivals: [Candidate], _ possible: String?) -> Bool {
            rivals.allSatisfy {
                $0.id == possible || (a - $0.primary >= 0.18 && b - $0.verifier >= 0.16)
            }
        }
        var choices: [Choice] = []
        for row in usable where row.length >= 3 {
            try Task.checkCancellation()
            let names = shortlist([rankings[row.clip.id]?.scores ?? []])
            var likely = Set<UUID>()
            for other in usable where other.clip.track == row.clip.track && !row.clip.range.overlaps(other.clip.range) {
                guard let v = other.verification, let rank = rankings[other.clip.id],
                      let a = VoiceQuality.cosine(row.vector.first, other.vector.first), a >= 0.70,
                      let b = VoiceQuality.cosine(row.vector.second, other.vector.second), b >= 0.64,
                      let c = VoiceQuality.cosine(row.vector.first, v.first), c >= 0.70,
                      let d = VoiceQuality.cosine(row.vector.second, v.second), d >= 0.64,
                      clears(a, b, rank.scores, names.first?.id),
                      clears(c, d, rank.verifiedScores, names.first?.id) else { continue }
                likely.insert(other.clip.id)
            }
            guard likely.count >= 2 else { continue }
            choices.append(Choice(row: row, names: names, likely: likely))
        }
        var chosen: [Prompt] = []
        var covered = Set<UUID>()
        var asked: [String: Int] = [:]
        // Stop at diminishing returns. A second position for one contact
        // must cover at least four additional turns. Never ask for a quota.
        while chosen.count < 8 {
            try Task.checkCancellation()
            var best: Choice?
            var high = 0
            for option in choices where !covered.contains(option.row.clip.id) {
                let repeatCount = option.names.count == 1 ? asked[option.names[0].id, default: 0] : 0
                let gain = option.likely.subtracting(covered).count
                guard repeatCount < 2, gain >= (repeatCount == 0 ? 2 : 4) else { continue }
                var next = covered.union(option.likely)
                next.insert(option.row.clip.id)
                let saved = membership.count { !$0.isSubset(of: covered) && $0.isSubset(of: next) }
                let score = (gain + 4 * saved) * option.row.quality / (1 + repeatCount)
                if score > high { best = option; high = score }
            }
            guard let best else { break }
            if best.names.count == 1 { asked[best.names[0].id, default: 0] += 1 }
            chosen.append(Prompt(clips: [best.row.clip], quality: best.row.quality, candidates: best.names))
            capture?(best.row.clip.id, best.likely)
            covered.formUnion(best.likely)
            covered.insert(best.row.clip.id)
        }
        return chosen
    }
}

extension SpeakerRecognition.Bank {
    /// Only human-labelled clips from this meeting get a separate comparison.
    /// The caller has already excluded the query and all overlapping audio.
    func roomWinner(_ raw: SpeakerRecognition.Pair, _ enhanced: SpeakerRecognition.Pair,
                    here: [String: [SpeakerRecognition.Pair]], all: [String: [SpeakerRecognition.Pair]]) -> String? {
        typealias Check = SpeakerRecognition.Separation
        var result: String?
        for (id, refs) in here {
            guard refs.contains(where: { ref in
                [raw, enhanced].allSatisfy { input in
                    guard let hit = Check.score(input, [ref]), hit.a >= 0.70, hit.b >= 0.64 else { return false }
                    for (other, samples) in all where other != id {
                        // The nearest competitor includes individual room samples
                        // even when averaging the directory would hide them.
                        guard let rival = Check.score(input, samples),
                              hit.a - rival.a >= 0.18, hit.b - rival.b >= 0.16 else { return false }
                    }
                    for (other, witnesses) in here where other != id {
                        for witness in witnesses {
                            guard let score = Check.score(input, [witness]),
                                  hit.a - score.a >= 0.18, hit.b - score.b >= 0.16 else { return false }
                        }
                    }
                    return true
                }
            }) else { continue }
            guard result == nil else { return nil }
            result = id
        }
        return result
    }
}

extension SpeakerRecognition {
    /// Keep the original subgroups. A match to B cannot bridge A and C unless
    /// A and C also agree, even if all three have the same suggested name.
    private struct Component {
        let prompt: Prompt
        let rows: [Reading]
        let candidates: Set<String>
        let unanimous: Bool
        let safeDefault: Bool
        let stable: Bool

        init(_ prompt: Prompt, byID: [UUID: Reading], ranks: [UUID: Bank.Ranking]) {
            self.prompt = prompt
            rows = prompt.clips.compactMap { byID[$0.id] }
            let ids = Set(prompt.candidates.map(\.id))
            candidates = ids
            func supports(_ row: Reading, strict: Bool) -> Bool {
                guard let rank = ranks[row.clip.id], !rank.conflict, !rank.splitLeaders,
                      row.verification != nil, ids.count == 1, let id = ids.first else { return false }
                if strict && (row.strong || row.length < 2.5 || row.quality < 60) { return false }
                return [rank.scores, rank.verifiedScores].allSatisfy { scores in
                    guard let own = scores.first(where: { $0.id == id }), own.qualifies else { return false }
                    if strict && (own.primary < 0.55 || own.verifier < 0.50) { return false }
                    let gap: Float = strict ? 0.10 : 0.025
                    return scores.allSatisfy { $0.id == id ||
                        (own.primary - $0.primary >= gap && own.verifier - $0.verifier >= gap) }
                }
            }
            unanimous = rows.count == prompt.count && rows.allSatisfy { supports($0, strict: false) }
            stable = rows.allSatisfy { row in
                guard let rank = ranks[row.clip.id] else { return false }
                return !rank.conflict && !rank.splitLeaders && rank.winner == nil
            }
            safeDefault = unanimous && rows.allSatisfy { supports($0, strict: true) }
        }

        func similarity(to other: Self) throws -> Float? {
            guard stable, other.stable, candidates == other.candidates, rows.count == prompt.count, other.rows.count == other.prompt.count,
                  !rows.isEmpty, !other.rows.isEmpty else { return nil }
            let supported = unanimous && other.unanimous
            // Weak or absent identity evidence requires stronger acoustic agreement.
            let floorA: Float = supported ? 0.34 : 0.42
            let floorB: Float = supported ? 0.30 : 0.38
            var sumA: Float = 0, sumB: Float = 0
            for a in rows {
                try Task.checkCancellation()
                guard let av = a.verification else { return nil }
                for b in other.rows {
                    guard let bv = b.verification, a.clip.track == b.clip.track,
                          !a.clip.range.overlaps(b.clip.range),
                          let x = VoiceQuality.cosine(a.vector.first, b.vector.first), x >= floorA,
                          let y = VoiceQuality.cosine(a.vector.second, b.vector.second), y >= floorB,
                          let u = VoiceQuality.cosine(av.first, bv.first), u >= floorA,
                          let v = VoiceQuality.cosine(av.second, bv.second), v >= floorB else { return nil }
                    sumA += min(x,u)
                    sumB += min(y,v)
                }
            }
            let count = Float(rows.count * other.rows.count)
            let a = sumA / count, b = sumB / count
            guard a >= (supported ? 0.49 : 0.56), b >= (supported ? 0.44 : 0.50) else { return nil }
            return a + b
        }
    }

    static func reviewBatches(_ prompts: [Prompt], readings: [Reading],
                              rankings: [UUID: Bank.Ranking]) throws -> [Prompt] {
        let byID = Dictionary(uniqueKeysWithValues: readings.map { ($0.clip.id, $0) })
        var batches: [[Component]] = []
        for prompt in prompts {
            try Task.checkCancellation()
            let next = Component(prompt, byID: byID, ranks: rankings)
            var best: Int?
            var score: Float = 0
            for i in batches.indices {
                var weakest = Float.infinity
                for member in batches[i] {
                    guard let value = try next.similarity(to: member) else { weakest = 0; break }
                    weakest = min(weakest, value)
                    if weakest <= score { break }
                }
                if weakest > score { best = i; score = weakest }
            }
            if let best { batches[best].append(next) } else { batches.append([next]) }
        }
        return batches.flatMap { batch -> [Prompt] in
            let first = batch[0].prompt
            let clips = batch.flatMap { $0.prompt.clips }
            var result = first
            if batch.count > 1 {
                let ranked = shortlist(clips.map { rankings[$0.id]?.scores ?? [] })
                guard Set(ranked.map(\.id)) == batch[0].candidates else { return batch.map(\.prompt) }
                result = Prompt(clips: clips, quality: first.quality, candidates: ranked)
                result.unsupportedCandidates = first.unsupportedCandidates
                result.componentCount = batch.count
            }
            result.recommendsBatch = clips.count > 1 && batch.allSatisfy(\.safeDefault)
            return [result]
        }.sorted {
            $0.count == $1.count ? $0.clip.range.lowerBound < $1.clip.range.lowerBound : $0.count > $1.count
        }
    }
}

extension SpeakerRecognition {
    /// In-memory only. No PCM, files, names from old speaker groups or writes.
    struct LiveIndex: Sendable {
        let bank: Bank
        let rows: [UUID: Reading]
        var projected: [UUID: Set<UUID>] = [:]
    }

    public struct LiveResult: Sendable {
        public let remaining: [Prompt]
        public let matched: Int
    }

    /// Revisit the original, unvisited prompts on every change. A later label
    /// may contradict an earlier prediction, in which case it must resurface.
    @concurrent public func refreshReview(in note: Meeting, samples: [UUID: Identity],
                                          answered: Set<UUID>, upcoming: [Prompt],
                                          active: UUID? = nil, noise: Set<UUID> = [],
                                          focusOnly: Bool = false, sampling: Bool = false) async throws -> LiveResult {
        guard let live, !samples.isEmpty || !noise.isEmpty else { return LiveResult(remaining: upcoming, matched: 0) }
        var bank = live.bank
        let replaced = noise.union(samples.keys)
        for key in Array(bank.local.keys) {
            bank.local[key]?.removeAll { replaced.contains($0.0) }
        }
        for (id, person) in samples {
            try Task.checkCancellation()
            guard let row = live.rows[id], row.quality >= 60, row.verification != nil else { continue }
            let evidence = KnownVoice.Evidence(source: note.id, line: id, track: row.clip.track,
                start: row.clip.range.lowerBound, seconds: row.length, enhanced: false)
            bank.overlaps[id] = VoiceRegrouping.overlappingLines(note, evidence: [evidence], timelines: [:])
            bank.approvedHere.insert(id)
            bank.local[person.id, default: []].append((id, row.vector))
            if bank.identities[person.id] == nil { bank.identities[person.id] = person }
        }
        let cache = Separation.Cache()
        var ranks: [UUID: Bank.Ranking] = [:]
        var matched = 0
        let focus = Set(upcoming.flatMap { $0.clips.map(\.id) })
        for (id, row) in live.rows where !answered.contains(id) && samples[id] == nil {
            if focusOnly && !focus.contains(id) { continue }
            try Task.checkCancellation()
            let rank = bank.rank(row, cache: cache)
            ranks[id] = rank
            if rank.winner != nil { matched += 1 }
        }
        var playing: Prompt?
        var remaining = upcoming.flatMap { item -> [Prompt] in
            guard !item.deferred, item.clips.allSatisfy({ ranks[$0.id] != nil }) else { return [item] }
            if sampling, active != item.id, let targets = live.projected[item.id] {
                let useful = targets.lazy.filter { id in
                    guard let rank = ranks[id] else { return false }
                    return rank.winner == nil && !rank.conflict && !rank.splitLeaders
                }.prefix(2)
                if useful.count < 2 { return [] }
            }
            if active == item.id, let winner = ranks[item.id]?.winner, let person = bank.identities[winner] {
                var pinned = Prompt(clips: [item.clip], quality: item.quality, candidates: [])
                pinned.provisionalName = person.displayName
                playing = pinned
            }
            let clips = item.clips.filter { ranks[$0.id]?.winner == nil }
            func conflicted(_ clip: VoiceAudit.Clip) -> Bool {
                ranks[clip.id]?.conflict == true || ranks[clip.id]?.splitLeaders == true
            }
            func refreshed(_ subset: [VoiceAudit.Clip]) -> Prompt {
                let first = subset[0]
                let scores = subset.compactMap { ranks[$0.id] }
                let names = Self.shortlist(scores.map(\.scores))
                var updated = Prompt(clips: subset, quality: live.rows[first.id]?.quality ?? 0, candidates: names)
                updated.componentCount = item.componentCount
                updated.unsupportedCandidates = Set(names.filter { candidate in
                    !scores[0].scores.contains { $0.id == candidate.id && $0.qualifies }
                }.map(\.id))
                updated.recommendsBatch = updated.count > 1 && Component(updated, byID: live.rows, ranks: ranks).safeDefault
                return updated
            }
            guard !clips.isEmpty else { return [] }
            guard clips.contains(where: conflicted) else { return [refreshed(clips)] }
            return clips.map { clip in
                if !conflicted(clip) { return refreshed([clip]) }
                var conflict = Prompt(clips: [clip], quality: 0, candidates: [])
                conflict.conflictingAudio = true
                return conflict
            }
        }
        if let playing { remaining.insert(playing, at: 0) }
        return LiveResult(remaining: remaining, matched: matched)
    }
}

extension SpeakerRecognition.Prompt {
    /// Only used to rebuild the unvisited pool before re-scoring it.
    public func excluding(_ seen: Self) -> Self? {
        let ids = Set(seen.clips.map(\.id))
        let rest = clips.filter { !ids.contains($0.id) }
        guard !rest.isEmpty else { return nil }
        if rest.count == count { return self }
        return Self(clips: rest, quality: 0, candidates: [])
    }
}
