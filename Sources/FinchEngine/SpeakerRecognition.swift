import Foundation

/// No persistent embeddings outside the directory. The group on a transcript
/// row is never a vote in the identity ranking.
public struct SpeakerRecognition: Sendable {
    typealias Pair = MeetingVoiceIndex.Pair
    public struct Prompt: Identifiable, Sendable {
        public let clip: VoiceAudit.Clip
        public var id: UUID { clip.id }
        public let count: Int
        public let quality: Int
        public let conflict: Bool
    }
    public struct Person: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let count: Int
        public let example: VoiceAudit.Clip
    }
    public let people: [Person]
    public let prompts: [Prompt]
    public let checked: Int
    public let assignedIDs: Set<UUID>
    public var assigned: Int { assignedIDs.count }
    public let changed: Int
    public let excluded: Int
    public let missingProfiles: Int
    public let total: Int
    public var unresolved: Int { total - assigned - excluded }

    struct Reading {
        let clip: VoiceAudit.Clip
        let vector: Pair
        let quality: Int
        let strong: Bool
        var length: Double { clip.range.upperBound - clip.range.lowerBound }
    }

    struct Bank {
        var directory: [String: [Pair]] = [:]
        var local: [String: [(UUID, Pair)]] = [:]
        var negative: [String: [Pair]] = [:]

        func rank(_ item: Reading) -> (winner: String?, conflict: Bool) {
            var all = directory
            for (id, entries) in local {
                let others = entries.filter { $0.0 != item.clip.id }.map(\.1)
                if !others.isEmpty { all[id, default: []].append(contentsOf: others) }
            }
            let decision = MeetingVoiceIndex.decision(item.vector, bank: all, duration: item.length,
                shortTurn: item.strong, negatives: negative)
            if let winner = decision.winner { return (winner, false) }
            // An inconclusive ranking can suggest a question, never an assignment.
            let similar = all.values.filter { samples in
                samples.contains {
                    (VoiceQuality.cosine($0.first, item.vector.first) ?? 0) >= 0.42 ||
                    (VoiceQuality.cosine($0.second, item.vector.second) ?? 0) >= 0.36
                }
            }
            return (nil, similar.count > 1 || decision.suspect)
        }
    }

    // Match directly to a clear exemplar. Never chain A~B~C or propagate a
    // listener's answer through a cluster. Re-score its members independently.
    static func groups(_ rows: [Reading]) throws -> [[Reading]] {
        var groups: [[Reading]] = []
        for item in rows.sorted(by: {
            $0.quality == $1.quality ? $0.clip.range.lowerBound < $1.clip.range.lowerBound : $0.quality > $1.quality
        }) {
            try Task.checkCancellation()
            var best: Int?
            var score: Float = 0
            for (i, group) in groups.enumerated() {
                let anchor = group[0].vector
                guard let a = VoiceQuality.cosine(item.vector.first, anchor.first), a >= 0.56,
                      let b = VoiceQuality.cosine(item.vector.second, anchor.second), b >= 0.48,
                      a + b > score else { continue }
                best = i
                score = a + b
            }
            if let best { groups[best].append(item) } else { groups.append([item]) }
        }
        return groups.sorted { $0.count == $1.count ? $0[0].quality > $1[0].quality : $0.count > $1.count }
    }

    static func windows(_ note: Meeting) -> [VoiceAudit.Clip] {
        var result: [VoiceAudit.Clip] = []
        for track in note.tracks {
            let rows = note.utterances.filter { $0.track == track && $0.start.isFinite && $0.end.isFinite }
                .sorted { $0.start < $1.start }
            var previous = 0.0
            for (i, line) in rows.enumerated() {
                defer { previous = max(previous, line.end) }
                let start = max(previous, line.start)
                let end = min(line.end, i+1 < rows.count ? rows[i+1].start : line.end)
                guard end - start >= 0.8 else { continue }
                let pad = min(0.08, (end - start - 0.8) / 2)
                result.append(.init(line: line, range: start + pad ..< min(end - pad, start + pad + 10)))
            }
        }
        return result
    }

    @concurrent public static func analyze(_ source: Meeting, vault: NotebookVault, directory: [KnownVoice],
        personal: UUID?, enhanced: Bool, backend: TurnBackend, timelines: [UUID: RecordingEdit],
        fresh: Set<UUID> = [], detectNoise: Bool = true, progress: NotebookIntelligence.Progress) async throws -> (Meeting, Self) {
        let primary = try TurnExtractor(backend: backend)
        let verifier = try TurnExtractor(verify: true, backend: backend)
        let detector = try SoloSpeech()
        let roster = source.matchingContacts(directory)
        let index = VoiceIdentityIndex(directory)
        let profiles = try TurnReview.profiles(roster, primary: primary, verifier: verifier)
        let people = Dictionary(uniqueKeysWithValues: roster.map { ($0.id.uuidString, $0) })
        var bank = Bank()
        for profile in profiles {
            bank.directory[profile.id.uuidString] = zip(profile.primary, profile.verifier).map { Pair(first: $0, second: $1) }
        }
        var keys: [String: String] = [:]
        var destinations: [String: String] = [:]
        for speaker in source.speakers where speaker.isIndividual {
            let contact = speaker.confirmedVoiceID ?? (speaker.isMe ? personal : index.unique(speaker.name)?.id)
            let key = contact?.uuidString ?? speaker.id
            keys[speaker.id] = key
            if destinations[key] == nil || speaker.confirmedVoiceID != nil { destinations[key] = speaker.id }
        }
        let lines = Dictionary(source.utterances.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var readers: [URL: TurnAudio] = [:]
        func extract(_ clip: VoiceAudit.Clip) throws -> (Pair, [Float])? {
            guard let location = VoiceAudit.location(source, clip: clip) else { return nil }
            let url = vault.audio(clip.track, for: location.id, enhanced: enhanced)
            if readers[url] == nil { readers[url] = try TurnAudio(url) }
            guard let reader = readers[url],
                  let audio = try VoiceAudit.completeSamples(clip, reader: reader, shift: location.shift),
                  let a = primary.embedding(audio), let b = verifier.embedding(audio) else { return nil }
            return (Pair(first: a, second: b), audio)
        }
        let selected = (source.confirmedVoiceExamples ?? []).union(source.meetingVoiceSamples ?? [])
        var samples = Set<UUID>()
        for line in source.utterances {
            try Task.checkCancellation()
            let rejected = line.voiceIssue == .different
            guard let owner = keys[line.speaker], !line.overlap,
                  line.voiceIssue == nil || rejected,
                  selected.contains(line.id) || (line.reviewExcerpt != nil && (line.reviewedSpeaker == line.speaker || rejected))
            else { continue }
            let lo = line.start + (line.reviewExcerpt?.lowerBound ?? 0)
            let hi = min(line.end, line.start + (line.reviewExcerpt?.upperBound ?? 10))
            guard lo >= line.start, hi - lo >= 1.5, hi - lo <= 10.001,
                  let (pair, _) = try extract(.init(line: line, range: lo..<hi)) else { continue }
            if rejected { bank.negative[owner, default: []].append(pair) }
            else {
                bank.local[owner, default: []].append((line.id, pair))
                samples.insert(line.id)
            }
        }
        let windows = windows(source)
        var readings: [Reading] = []
        for (i, window) in windows.enumerated() {
            try Task.checkCancellation()
            if i % 12 == 0 || i+1 == windows.count {
                await progress(String(format: String(localized: "Comparing voices · %@/%@"), (i+1).formatted(), windows.count.formatted()))
            }
            guard let line = lines[window.id] else { continue }
            let length = window.range.upperBound - window.range.lowerBound
            let clean = length >= 2.5 ? try VoiceAudit.crop(window, in: source, vault: vault, enhanced: enhanced,
                                                          readers: &readers, detector: detector) : nil
            let clip = clean ?? window
            guard let (pair, pcm) = try extract(clip) else { continue }
            let rating = VoiceQuality.rank(pcm, embedding: nil, contact: nil, directory: [], source: source.id, line: line.id)
            let suitable = clean != nil && !rating.issue && clip.range.upperBound - clip.range.lowerBound >= 3
            readings.append(Reading(clip: clip, vector: pair, quality: suitable ? rating.score : 0,
                                    strong: line.requiresStrongVoiceMatch || clean == nil || line.unsuitableVoice))
        }
        try Task.checkCancellation()
        var note = source
        note.resetVoiceMatches()
        note.previousTranscript = nil
        var targets: [UUID: String] = [:]
        var unknown: [Reading] = []
        var conflicts = Set<UUID>()
        var examples: [String: Reading] = [:]
        var counts: [String: Int] = [:]
        for item in readings {
            try Task.checkCancellation()
            let id = item.clip.id
            guard let line = lines[id] else { continue }
            let result = bank.rank(item)
            let key = keys[line.speaker]
            // Confirmed reference recordings remain anchors. Score them too,
            // without treating the query itself as a second vote.
            let winner = fresh.contains(id) ? key : result.winner
            if samples.contains(id), !fresh.contains(id), winner != key, item.quality >= 60 {
                // A prior sample and independent evidence disagree. Do not
                // learn a new identity for the old reference by accident.
                if winner != nil {
                    conflicts.insert(id)
                    unknown.append(item)
                }
                continue
            }
            if let winner, !line.overlap, line.voiceIssue == nil || line.voiceIssue == .different {
                if destinations[winner] == nil, let contact = people[winner] {
                    let destination = note.addSpeaker(name: contact.name)
                    note.rename(destination, to: contact.name, voiceID: contact.id)
                    destinations[winner] = destination
                }
                guard let target = destinations[winner] else { continue }
                targets[id] = target
                counts[target, default: 0] += 1
                if examples[target] == nil || item.quality > (examples[target]?.quality ?? 0) { examples[target] = item }
            } else if item.quality >= 60, !line.unsuitableVoice, !line.requiresStrongVoiceMatch, !samples.contains(id) {
                unknown.append(item)
                if result.conflict { conflicts.insert(id) }
            }
        }
        let assignedIDs = Set(targets.keys)
        let clusters = try groups(unknown)
        let anonymous = Set(source.speakers.filter(\.needsName).map(\.id))
        let members = Dictionary(grouping: source.utterances, by: \.speaker).mapValues { Set($0.map(\.id)) }
        var prompts: [Prompt] = []
        for cluster in clusters {
            let item = cluster[0]
            let unclaimed = cluster.filter { anonymous.contains($0.clip.speaker) && !samples.contains($0.clip.id) }
            if unclaimed.count >= 2 {
                let target = note.anonymousDestination(for: Set(unclaimed.map(\.clip.id)), members: members)
                for reading in unclaimed { targets[reading.clip.id] = target }
            }
            if prompts.count < 8 {
                prompts.append(Prompt(clip: item.clip, count: cluster.count, quality: item.quality,
                                      conflict: conflicts.contains(item.clip.id)))
            }
        }
        let changed = note.applyRecognition(targets, samples: selected.union(samples))
        let noise = detectNoise ? try await BackgroundNoise.detect(note, vault: vault, directory: directory, timelines: timelines) : [:]
        for i in note.speakers.indices {
            if let gap = noise[note.speakers[i].id], counts[note.speakers[i].id] == nil {
                note.speakers[i].markBackgroundNoise(gapDB: gap)
            }
        }
        let excluded = note.noiseIDs
        let shorts = note.shortTurnIDs
        let ignored = Set(note.utterances.filter { excluded.contains($0.speaker) || shorts.contains($0.id) }.map(\.id))
        prompts.removeAll { ignored.contains($0.id) }
        let details = counts.compactMap { id, count -> Person? in
            guard let example = examples[id] else { return nil }
            return Person(id: id, name: note.label(id), count: count, example: example.clip)
        }.sorted { $0.count > $1.count }
        return (note, Self(people: details, prompts: prompts, checked: readings.count, assignedIDs: assignedIDs.subtracting(ignored),
                           changed: changed, excluded: ignored.count, missingProfiles: roster.count - profiles.count,
                           total: source.utterances.count))
    }
}

extension Meeting {
    mutating func anonymousDestination(for ids: Set<UUID>, members: [String: Set<UUID>]) -> String {
        // Reusing a partial source group would pull unrelated turns into this cluster.
        if let existing = members.first(where: { $0.value == ids }) { return existing.key }
        return addSpeaker()
    }

    @discardableResult mutating func applyRecognition(_ targets: [UUID: String], samples: Set<UUID> = []) -> Int {
        // No previous label counts as biometric evidence. Separate unresolved
        // turns from the named speaker, retaining explicit reference links.
        let named = Set(speakers.filter { $0.isIndividual && !$0.needsName }.map(\.id))
        var pending = speakers.first { $0.isMixed && $0.name.isEmpty }?.id
        var brief: String?
        var changed = 0
        var moves: [UUID: (String,String)] = [:]
        for i in utterances.indices {
            let line = utterances[i]
            guard let target = targets[line.id] else {
                guard !samples.contains(line.id) else { continue }
                utterances[i].reviewedSpeaker = nil
                if line.isShortTurnCandidate { utterances[i].shortAttribution = .unassigned }
                guard named.contains(line.speaker) else { continue }
                if line.isShortTurnCandidate {
                    if brief == nil { brief = addSpeaker() }
                    if let brief { utterances[i].speaker = brief }
                } else {
                    if pending == nil {
                        pending = addSpeaker()
                        speakers[speakers.count - 1].isMixed = true
                    }
                    if let pending { utterances[i].speaker = pending }
                }
                changed += 1
                continue
            }
            if line.requiresStrongVoiceMatch { utterances[i].shortAttribution = .verified }
            guard target != line.speaker else { continue }
            moves[line.id] = (line.speaker, target)
            utterances[i].speaker = target
            utterances[i].reviewedSpeaker = nil
            if !samples.contains(line.id) { utterances[i].reviewExcerpt = nil }
            utterances[i].voiceIssue = nil
            changed += 1
        }
        for i in recap.items.indices {
            guard let id = recap.items[i].citation, let move = moves[id], recap.items[i].owner == move.0 else { continue }
            recap.items[i].owner = move.1
        }
        voiceChecks = nil
        return changed
    }
}
