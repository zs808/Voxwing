import Foundation

public struct TurnReview: Sendable {
    public var speakers: [Speaker]
    public var checks: [VoiceCheck]
    public var count: Int { speakers.count { $0.voiceSuggestion == true } }
    public var profiles: Int
    /// Only a successful second opinion can resolve an earlier disputed turn.
    public private(set) var resolvedChecks: Set<UUID> = []
    public private(set) var verifiedShorts: Set<UUID> = []

    struct Probe: Sendable {
        let line: Utterance
        let range: Range<Double>
        var length: Double { range.upperBound - range.lowerBound }
        var needsStrongEvidence: Bool { length < 1.5 || line.requiresStrongVoiceMatch }
    }
    struct Hit {
        let id: UUID
        let score: Float
        let gap: Float
    }

    static func best(_ scores: [UUID: Float]) -> Hit? {
        let top = scores.filter { $0.value.isFinite }.sorted { $0.value > $1.value }
        guard let first = top.first else { return nil }
        return Hit(id: first.key, score: first.value, gap: first.value - (top.dropFirst().first?.value ?? 0))
    }

    static func challenge(_ match: Hit, duration: Double, against id: UUID?) -> Bool {
        duration >= 1.5 && match.score >= 0.45 && match.gap >= 0.12 && match.id != id
    }

    static func agrees(_ match: Hit, _ check: Hit?) -> Bool {
        guard let check else { return false }
        return check.id == match.id && check.score >= 0.38 && check.gap >= 0.10
    }

    // Both meeting and directory matching require a wider lead for short speech.
    static func strongShortPrimary(_ score: Float, gap: Float) -> Bool {
        score >= 0.60 && gap >= 0.16
    }

    static func strongShortVerifier(_ score: Float, gap: Float) -> Bool {
        score >= 0.52 && gap >= 0.14
    }

    /// Keep only a contiguous solo interval. Explicit overlaps, noise, manual
    /// single-line edits and locally isolated microphone self tracks stay untouched.
    static func probes(_ note: Meeting, track: AudioTrack) -> [Probe] {
        let people = Set(note.speakers.filter { !$0.isNoise && !$0.isMe }.map(\.id))
        let rows = note.utterances.filter { $0.track == track }.sorted { $0.start < $1.start }
        var result: [Probe] = []
        var previous = 0.0
        for (i, line) in rows.enumerated() {
            defer { previous = max(previous, line.end) }
            guard people.contains(line.speaker), !line.unsuitableVoice, !line.edited, note.confirmedVoiceExamples?.contains(line.id) != true,
                  note.meetingVoiceSamples?.contains(line.id) != true, line.reviewedSpeaker != line.speaker else { continue }
            let start = max(previous, line.start)
            let end = min(line.end, i+1 < rows.count ? rows[i+1].start : line.end)
            let pad = min(0.08, (end - start) * 0.07)
            guard end - start - 2 * pad >= 0.4 else { continue }
            result.append(Probe(line: line, range: (start + pad)..<min(end - pad, start + pad + 10)))
        }
        return result
    }

    private struct Profile {
        let id: UUID
        var primary: [[Float]]
        var verifier: [[Float]]
        var learned: [KnownVoice.Evidence] = []
    }

    private static func profiles(_ roster: [KnownVoice], primary: TurnExtractor, verifier: TurnExtractor) throws -> [Profile] {
        var profiles: [Profile] = []
        for person in roster {
            try Task.checkCancellation()
            let clips = (person.evidence ?? [:]).sorted { $0.key < $1.key }.map(\.value).filter(\.ready)
            var profile = Profile(id: person.id, primary: clips.compactMap(\.primary), verifier: clips.compactMap(\.verifier))
            if clips.isEmpty, let bytes = person.referenceMP3 {
                let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
                try NotebookVault.makePrivate(scratch)
                defer { try? FileManager.default.removeItem(at: scratch) }
                let file = scratch.appending(path: "reference.mp3")
                try bytes.write(to: file)
                if let pcm = try? TurnAudio(file).read(0..<10), let a = primary.embedding(pcm), let b = verifier.embedding(pcm) {
                    profile.primary = [a]
                    profile.verifier = [b]
                }
            }
            guard !profile.primary.isEmpty else { continue }
            // Learned samples support an enrollment but never establish an identity alone.
            profile.learned = (person.corrections ?? []).compactMap(\.evidence).filter(\.ready)
            profiles.append(profile)
        }
        return profiles
    }

    private static func scores(_ query: [Float], against roster: [Profile], verify: Bool) -> [UUID: Float] {
        var scores: [UUID: Float] = [:]
        for person in roster {
            let matches = (verify ? person.verifier : person.primary).compactMap { VoiceQuality.cosine(query, $0) }
            guard !matches.isEmpty else { continue }
            let top = matches.sorted(by: >).prefix(3)
            let anchor = top.reduce(0,+) / Float(top.count)
            let learned = person.learned.compactMap { item -> Float? in
                guard let vector = verify ? item.verifier : item.primary else { return nil }
                return VoiceQuality.cosine(query, vector)
            }.max() ?? anchor
            scores[person.id] = anchor + (anchor > 0.3 ? min(0.04, max(0, learned - anchor) * 0.2) : 0)
        }
        return scores
    }

    private struct Reading {
        let probe: Probe
        let scores: [UUID: Float]
    }

    static func representative(_ observations: [(Double, [UUID: Float])]) -> Hit? {
        let selected = observations.sorted { $0.0 > $1.0 }.prefix(3)
        let weight = selected.reduce(0.0) { $0 + min(5, $1.0) }
        guard weight >= 2 else { return nil }
        var grouped: [UUID: Float] = [:]
        for (length, scores) in selected {
            for (id, score) in scores { grouped[id, default: 0] += Float(min(length,5)/weight) * score }
        }
        guard let hit = best(grouped), hit.score >= 0.38, hit.gap >= 0.08 else { return nil }
        return hit
    }

    static func candidate(_ first: Hit) -> Bool { first.score >= 0.38 && first.gap >= 0.08 }

    static func corroborated(_ first: Hit, _ second: Hit, length: Double) -> Bool {
        length >= 0.8 && first.id == second.id && candidate(first) && second.score >= 0.32 && second.gap >= 0.06
    }

    /// Only independent, strict matches from the original group count as
    /// evidence. A supported turn can never become a vote in this pass.
    static func withGroupSupport(_ note: Meeting, directory: [KnownVoice], strict: [UUID: UUID],
                                 candidates: [UUID: UUID]) -> [UUID: UUID] {
        guard !candidates.isEmpty else { return strict }
        let index = VoiceIdentityIndex(directory)
        let disputed = Set((note.voiceChecks ?? []).map(\.speaker))
        var matches = strict
        let groups = Dictionary(grouping: note.utterances, by: \.speaker)
        for speaker in note.speakers where speaker.canAlignByVoice && !disputed.contains(speaker.id) {
            guard let lines = groups[speaker.id] else { continue }
            let votes = lines.compactMap { strict[$0.id] }
            guard votes.count >= 2, let person = votes.first, votes.allSatisfy({ $0 == person }),
                  speaker.suggestedName == nil || index.suggested(speaker)?.id == person else { continue }
            for line in lines where !line.requiresStrongVoiceMatch && candidates[line.id] == person && strict[line.id] == nil {
                matches[line.id] = person
            }
        }
        return matches
    }

    /// Unlike a review, regrouping does not need a known identity for the old
    /// group. Verify each proposed assignment against the selected roster.
    @concurrent public static func regroup(_ note: Meeting, vault: NotebookVault, directory: [KnownVoice],
                                           selected: Set<UUID>, enhanced: Bool,
                                           timelines: [UUID: RecordingEdit] = [:],
                                           backend: TurnBackend = .sherpa,
                                           progress: NotebookIntelligence.Progress) async throws -> VoiceRegrouping {
        let roster = directory.filter { selected.contains($0.id) }
        guard roster.count >= 2, roster.count == selected.count, Set(roster.map(\.id)) == selected,
              roster.allSatisfy({ $0.hasReviewAudio && !$0.name.trimmed.isEmpty }),
              Set(roster.map(\.displayName)).count == roster.count else { throw VoiceRegrouping.Failure.participants }
        try Task.checkCancellation()
        let primary = try TurnExtractor(backend: backend)
        let verifier = try TurnExtractor(verify: true, backend: backend)
        let bank = try profiles(roster, primary: primary, verifier: verifier)
        guard bank.count == roster.count else { throw VoiceRegrouping.Failure.audio }
        let protected = VoiceRegrouping.protectedLines(note, directory: directory, timelines: timelines)
        let probes = note.tracks.flatMap { Self.probes(note, track: $0) }
            .filter { $0.length >= 0.8 && !protected.contains($0.line.id) }
        let longCounts = probes.reduce(into: [String: Int]()) { counts, probe in
            if !probe.needsStrongEvidence { counts[probe.line.speaker, default: 0] += 1 }
        }
        let eligible = Set(note.speakers.filter { $0.canAlignByVoice && longCounts[$0.id, default: 0] >= 2 }.map(\.id))
        var verified: [UUID: UUID] = [:]
        var shortMatches: [UUID: UUID] = [:]
        var candidates: [UUID: UUID] = [:]
        var index = 0
        for track in note.tracks {
            let items = probes.filter { $0.line.track == track }
            guard !items.isEmpty else { continue }
            try Task.checkCancellation()
            let file = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhanced)
            defer { file.cleanUp() }
            let reader = try TurnAudio(file.url)
            for probe in items {
                try Task.checkCancellation()
                index += 1
                if index == 1 || index % 16 == 0 || index == probes.count {
                    await progress(String(format: String(localized: "Regrouping turns · %@/%@"), "\(index)", "\(probes.count)"))
                }
                let pcm = try reader.read(probe.range)
                guard let vector = primary.embedding(pcm) else { continue }
                let first = scores(vector, against: bank, verify: false)
                guard first.count == roster.count, let hit = best(first) else { continue }
                let brief = probe.needsStrongEvidence
                let strict = !brief && challenge(hit, duration: probe.length, against: nil)
                let short = brief && strongShortPrimary(hit.score, gap: hit.gap)
                let supporting = !brief && eligible.contains(probe.line.speaker) && candidate(hit)
                guard strict || short || supporting, let second = verifier.embedding(pcm) else { continue }
                let verifiedScores = scores(second, against: bank, verify: true)
                guard verifiedScores.count == roster.count, let check = best(verifiedScores) else { continue }
                if strict && agrees(hit, check) {
                    verified[probe.line.id] = hit.id
                } else if short && hit.id == check.id && strongShortVerifier(check.score, gap: check.gap) {
                    shortMatches[probe.line.id] = hit.id
                } else if supporting && corroborated(hit, check, length: probe.length) {
                    candidates[probe.line.id] = hit.id
                }
            }
        }
        try Task.checkCancellation()
        // Short turns may match independently but never vote for other turns.
        var matches = withGroupSupport(note, directory: directory, strict: verified, candidates: candidates)
        matches.merge(shortMatches) { _, short in short }
        return VoiceRegrouping.apply(to: note, directory: directory, selected: selected,
                                     verified: matches, protected: protected)
    }

    @concurrent static func analyze(_ note: Meeting, vault: NotebookVault, contacts: [KnownVoice],
                                    enhanced: Bool, backend: TurnBackend = .sherpa,
                                    disputed: Set<UUID> = [],
                                    progress: NotebookIntelligence.Progress) async throws -> TurnReview {
        var result = TurnReview(speakers: note.speakers, checks: [], profiles: 0)
        let roster = note.matchingContacts(contacts)
        guard roster.count >= 2, roster.contains(where: { $0.hasReviewAudio }) else { return result }
        let primary = try TurnExtractor(backend: backend)
        let verifier = try TurnExtractor(verify: true, backend: backend)
        let bank = try profiles(roster, primary: primary, verifier: verifier)
        result.profiles = bank.count
        guard bank.count >= 2 else { return result }
        var files: [AudioTrack: AudioFiles.RenderedTrack] = [:]
        defer { for file in files.values { file.cleanUp() } }
        var readers: [AudioTrack: TurnAudio] = [:]
        var observations: [String: [Reading]] = [:]
        let probes = note.tracks.flatMap { Self.probes(note, track: $0) }
        for (i, p) in probes.enumerated() {
            try Task.checkCancellation()
            if i % 32 == 0 {
                await progress(String(format: String(localized: "Checking turns · %@/%@"), "\(i+1)", "\(probes.count)"))
            }
            if readers[p.line.track] == nil {
                let file = try await AudioFiles.resolved(note, track: p.line.track, vault: vault, enhanced: enhanced)
                files[p.line.track] = file
                readers[p.line.track] = try TurnAudio(file.url)
            }
            guard let pcm = try readers[p.line.track]?.read(p.range), let v = primary.embedding(pcm) else { continue }
            let row = Reading(probe: p, scores: scores(v, against: bank, verify: false))
            observations[p.line.speaker, default: []].append(row)
        }
        var conflicts: [(Probe, Hit, Bool)] = []
        for i in result.speakers.indices {
            let speaker = result.speakers[i]
            guard let rows = observations[speaker.id] else { continue }
            if speaker.isMixed {
                // There is no single identity to confirm for this group.
                // Verify each candidate independently against the full roster.
                for row in rows where !row.probe.needsStrongEvidence && row.scores.count == roster.count {
                    guard let hit = best(row.scores),
                          challenge(hit, duration: row.probe.length, against: nil) else { continue }
                    conflicts.append((row.probe, hit, false))
                }
                continue
            }
            let name = speaker.name.nonEmpty ?? speaker.suggestedName
            var id: UUID?
            if let contact = speaker.confirmedVoiceID ?? (speaker.voiceSuggestion == true ? speaker.suggestedVoiceID : nil) {
                guard bank.contains(where: { $0.id == contact }) else { continue }
                id = contact
            } else if let name {
                let matches = roster.filter { $0.name == name }
                guard matches.count == 1, let match = matches.first, bank.contains(where: { $0.id == match.id }) else { continue }
                id = match.id
            } else if bank.count == roster.count, speaker.needsName,
                      let hit = representative(rows.filter { !$0.probe.line.requiresStrongVoiceMatch }.map { ($0.probe.length, $0.scores) }),
                      let contact = roster.first(where: { $0.id == hit.id }) {
                result.speakers[i].suggestVoice(contact, similarity: hit.score)
                id = hit.id
            }
            guard let id else { continue }
            for row in rows {
                if row.probe.line.isShortTurnCandidate {
                    // A group hint alone never establishes who gave a brief reply.
                    guard row.probe.length >= 0.8, row.scores.count == roster.count,
                          let hit = best(row.scores), hit.id == id, strongShortPrimary(hit.score, gap: hit.gap),
                          let pcm = try readers[row.probe.line.track]?.read(row.probe.range),
                          let second = verifier.embedding(pcm) else { continue }
                    let scores = scores(second, against: bank, verify: true)
                    if scores.count == roster.count, let check = best(scores), check.id == id,
                       strongShortVerifier(check.score, gap: check.gap) {
                        result.verifiedShorts.insert(row.probe.line.id)
                        result.resolvedChecks.insert(row.probe.line.id)
                    }
                    continue
                }
                guard let hit = best(row.scores), challenge(hit, duration: row.probe.length, against: nil) else { continue }
                let rechecking = hit.id == id
                if rechecking && (!disputed.contains(row.probe.line.id) || row.scores.count != roster.count) { continue }
                conflicts.append((row.probe, hit, rechecking))
            }
        }
        for (i, entry) in conflicts.enumerated() {
            try Task.checkCancellation()
            if i % 5 == 0 {
                await progress(String(format: String(localized: "Verifying conflicts · %@/%@"), "\(i+1)", "\(conflicts.count)"))
            }
            let (probe, hit, rechecking) = entry
            guard let pcm = try readers[probe.line.track]?.read(probe.range),
                  let second = verifier.embedding(pcm),
                  let checked = best(scores(second, against: bank, verify: true)), agrees(hit, checked) else { continue }
            if rechecking { result.resolvedChecks.insert(probe.line.id) }
            else { result.checks.append(VoiceCheck(line: probe.line, contact: hit.id, primary: hit.score, verifier: checked.score)) }
        }
        return result
    }
}

extension KnownVoice {
    public var hasReviewAudio: Bool {
        referenceMP3 != nil || evidence?.values.contains(where: \.ready) == true
    }
}

extension FileTranscriber {
    /// Refresh in memory. Callers only publish a complete result for the original input snapshot.
    public func reviewVoices(_ source: Meeting, vault: NotebookVault, contacts: [KnownVoice],
                             enhanced: Bool, dual: Bool, refreshing: Bool,
                             backend: TurnBackend = .sherpa,
                             progress: NotebookIntelligence.Progress) async throws -> TurnReview {
        var note = source
        if refreshing { note.resetVoiceMatches(keepingMixedHints: true) }
        let roster = note.matchingContacts(contacts)
        guard !roster.isEmpty else { return TurnReview(speakers: source.speakers, checks: source.voiceChecks ?? [], profiles: 0) }
        // Keep established suggestions on initial processing. Incomplete old libraries
        // still use the original model for names, never mix incompatible embeddings.
        if !dual || roster.count < 2 || !roster.allSatisfy(\.hasReviewAudio) {
            let old = try await rematch(note, vault: vault, contacts: contacts, enhanced: enhanced, keepingSuggestions: true)
            note.speakers = old.speakers
        }
        guard dual else { return TurnReview(speakers: note.speakers, checks: [], profiles: 0) }
        var result = try await TurnReview.analyze(note, vault: vault, contacts: contacts, enhanced: enhanced,
                                                  backend: backend, disputed: Set(source.voiceChecks?.map(\.id) ?? []),
                                                  progress: progress)
        if roster.count >= 2, roster.allSatisfy(\.hasReviewAudio), result.profiles < roster.count {
            let old = try await rematch(note, vault: vault, contacts: contacts, enhanced: enhanced, keepingSuggestions: true)
            result.speakers = old.speakers
        }
        return result
    }
}
