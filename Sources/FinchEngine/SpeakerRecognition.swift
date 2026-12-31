import Foundation

/// No persistent embeddings outside the directory. The group on a transcript
/// row is never a vote in the identity ranking.
public struct SpeakerRecognition: Sendable {
    public enum Phase: Equatable, Sendable {
        case comparing(current: Int, total: Int)
        case organizing

        public var status: String {
            switch self {
            case let .comparing(current, total):
                String(format: String(localized: "Comparing voices · %@/%@"), current.formatted(), total.formatted())
            case .organizing:
                String(localized: "Organizing speaker matches")
            }
        }
    }

    typealias Pair = MeetingVoiceIndex.Pair
    public struct Identity: Sendable, Hashable, Identifiable {
        public let name: String
        public let contact: UUID?
        public let displayName: String
        public var id: String { contact?.uuidString ?? "local:" + name }
        public init(_ name: String, contact: UUID?, displayName: String? = nil) {
            self.name = name
            self.contact = contact
            self.displayName = displayName ?? name
        }
    }

    public struct Candidate: Sendable, Identifiable {
        public let person: Identity
        public let primary: Float
        public let verifier: Float
        public var id: String { person.id }
        public fileprivate(set) var evidenceCount = 1
        var mean: Float { (primary + verifier) / 2 }
        var qualifies: Bool { primary >= 0.45 && verifier >= 0.40 }
    }

    public struct Prompt: Identifiable, Sendable {
        public enum Kind: Sendable, CaseIterable { case one, multiple, newVoice, insufficient }
        public let clips: [VoiceAudit.Clip]
        public var clip: VoiceAudit.Clip { clips[0] }
        public var id: UUID { clip.id }
        public var count: Int { clips.count }
        public let quality: Int
        public let candidates: [Candidate]
        public internal(set) var recommendsBatch = false
        public internal(set) var componentCount = 1
        public internal(set) var provisionalName: String?
        public var suggestedNoise = false
        public internal(set) var conflictingAudio = false
        public internal(set) var unsupportedCandidates = Set<String>()
        public func canSample(_ identity: Identity) -> Bool {
            !conflictingAudio && quality >= 60 && !unsupportedCandidates.contains(identity.id)
        }
        public var deferred: Bool { kind == .insufficient || suggestedNoise }
        public var kind: Kind {
            if quality < 0 { return .insufficient }
            if candidates.isEmpty { return .newVoice }
            return candidates.count == 1 ? .one : .multiple
        }
    }

    public enum Answer: Sendable { case person(Identity), noise }
    public struct Scope: Sendable, Equatable {
        public var contacts: Set<UUID>?
        public var local: Set<String>?
        public var guests: [String]
        public var approvedClips: Set<UUID> = []
        public init(contacts: Set<UUID>? = nil, local: Set<String>? = nil, guests: [String] = []) {
            self.contacts = contacts
            self.local = local
            self.guests = guests
        }
    }
    public var scope = Scope()
    public private(set) var version = 0
    public private(set) var decisions: [UUID: Answer] = [:]
    public struct Person: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let count: Int
        public let example: VoiceAudit.Clip
    }
    public let people: [Person]
    public private(set) var prompts: [Prompt]
    public private(set) var representatives: [Prompt] = []
    public private(set) var initialVoiceGroupCount = 0
    public var voiceGroups: [Prompt] { prompts.filter { !$0.deferred } }
    public var deferredGroups: [Prompt] { prompts.filter(\.deferred) }
    public let checked: Int
    public let assignedIDs: Set<UUID>
    public var assigned: Int { assignedIDs.count }
    public let excluded: Int
    public let missingProfiles: Int
    public let total: Int
    public var unresolved: Int { total - assigned - excluded }

    var live: LiveIndex?

    struct Reading: Sendable {
        let clip: VoiceAudit.Clip
        let vector: Pair
        let quality: Int
        let strong: Bool
        var verification: Pair?
        var requiresVerification = false
        var length: Double { clip.range.upperBound - clip.range.lowerBound }
    }

    struct Bank: Sendable {
        var directory: [String: [Pair]] = [:]
        var local: [String: [(UUID, Pair)]] = [:]
        var identities: [String: Identity] = [:]
        var overlaps: [UUID: Set<UUID>] = [:]
        var sourceIDs: [UUID: UUID] = [:]
        var approvedHere: Set<UUID> = []

        struct Ranking {
            let winner: String?
            let scores: [Candidate]
            var conflict = false
            var corroborated = false
            var splitLeaders = false
            var verifiedScores: [Candidate] = []
        }

        func rank(_ item: Reading, cache shared: Separation.Cache = .init()) -> Ranking {
            var all = directory
            var sources: [String: Set<UUID>] = [:]
            var recordings: [String: [UUID: [Pair]]] = [:]
            var here: [String: [Pair]] = [:]
            var filtered = false
            for (id, entries) in local {
                let others = entries.filter {
                    $0.0 != item.clip.id && overlaps[$0.0]?.contains(item.clip.id) != true
                }
                if others.count != entries.count { filtered = true }
                for (line, pair) in others {
                    if approvedHere.contains(line) {
                        here[id, default: []].append(pair)
                        continue
                    }
                    guard let source = sourceIDs[line] else { continue }
                    sources[id, default: []].insert(source)
                    recordings[id, default: [:]][source, default: []].append(pair)
                }
                let general = others.filter { !approvedHere.contains($0.0) }
                if !general.isEmpty { all[id, default: []].append(contentsOf: general.map(\.1)) }
            }
            let cache = filtered ? Separation.Cache() : shared
            func winner(_ pair: Pair) -> String? {
                Separation.winner(pair, bank: all, duration: item.length, strong: item.strong, sources: sources, cache: cache)
            }
            // A directory winner must also clear each competing meeting sample.
            // Averaging samples together could conceal a strong local rival.
            func clearsRoom(_ id: String) -> Bool {
                for (other, samples) in here where other != id {
                    for input in [item.vector, item.verification].compactMap({ $0 }) {
                        guard let own = Separation.score(input, all[id] ?? []) else { return false }
                        for sample in samples {
                            guard let rival = Separation.score(input, [sample]),
                                  own.a - rival.a >= 0.18, own.b - rival.b >= 0.16 else { return false }
                        }
                    }
                }
                return true
            }
            let raw = winner(item.vector)
            var conflict = false
            var split = false
            if let checked = item.verification {
                let second = winner(checked)
                if !here.isEmpty, !item.strong, item.length >= 2.5, item.quality >= 60,
                   let id = roomWinner(item.vector, checked, here: here, all: all),
                   raw == nil || raw == id, second == nil || second == id {
                    return Ranking(winner: id, scores: [])
                }
                if let raw, raw == second {
                    if clearsRoom(raw) { return Ranking(winner: raw, scores: []) }
                    conflict = true
                }
                if !conflict, !item.strong, item.length >= 2.5, item.quality >= 60,
                   let id = Separation.corroborated(item.vector, checked, bank: all, recordings: recordings, cache: cache) {
                    if clearsRoom(id) { return Ranking(winner: id, scores: [], corroborated: true) }
                    conflict = true
                }
                // A single encoder can disagree even when no joint candidate passes.
                // Keep conflicting clips out of future enrollment and batch decisions.
                func leaders(_ query: Pair) -> Set<String> {
                    let scores = all.compactMapValues { Separation.score(query, $0) }
                    var ids = Set<String>()
                    if let best = scores.values.map(\.a).max(), best >= 0.45 {
                        ids.formUnion(scores.filter { $0.value.a == best }.keys)
                    }
                    if let best = scores.values.map(\.b).max(), best >= 0.40 {
                        ids.formUnion(scores.filter { $0.value.b == best }.keys)
                    }
                    return ids
                }
                let first = leaders(item.vector), other = leaders(checked)
                split = first.count > 1 || other.count > 1
                conflict = conflict || !first.isEmpty && !other.isEmpty && first.isDisjoint(with: other)
                    || (raw != nil && other.count > 1) || (second != nil && first.count > 1)
            } else if !item.requiresVerification, let raw {
                if clearsRoom(raw) { return Ranking(winner: raw, scores: []) }
                conflict = true
            }
            // Keep raw scores for human review. Never select the higher of two paths.
            for (id, samples) in here { all[id, default: []].append(contentsOf: samples) }
            func candidates(_ pair: Pair) -> [Candidate] {
                all.compactMap { id, samples -> Candidate? in
                    guard let hit = Separation.score(pair, samples), let identity = identities[id] else { return nil }
                    return Candidate(person: identity, primary: hit.a, verifier: hit.b)
                }
            }
            return Ranking(winner: nil, scores: candidates(item.vector), conflict: conflict, splitLeaders: split,
                           verifiedScores: item.verification.map(candidates) ?? [])
        }
    }

    /// Require dual support on a majority of independent turns. Each turn has
    /// one vote regardless of duration or number of reference samples.
    static func shortlist(_ scores: [[Candidate]]) -> [Candidate] {
        let grouped = Dictionary(grouping: scores.joined(), by: \.id)
        let ranked = grouped.values.compactMap { evidence -> Candidate? in
            guard let first = evidence.first, evidence.count(where: \.qualifies) > scores.count / 2 else { return nil }
            let count = Float(evidence.count)
            var candidate = Candidate(person: first.person,
                                      primary: evidence.reduce(0) { $0 + $1.primary } / count,
                                      verifier: evidence.reduce(0) { $0 + $1.verifier } / count)
            candidate.evidenceCount = evidence.count
            return candidate.qualifies ? candidate : nil
        }.sorted { $0.mean == $1.mean ? $0.id < $1.id : $0.mean > $1.mean }
        guard let best = ranked.first else { return [] }
        return Array(ranked.prefix(3).filter { best.mean - $0.mean <= 0.12 })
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
                // A shared anchor can be removed by independent identification.
                // Never leave mutually dissimilar turns together in its absence.
                guard group.dropFirst().allSatisfy({ other in
                    (VoiceQuality.cosine(item.vector.first, other.vector.first) ?? -1) >= 0.56 &&
                    (VoiceQuality.cosine(item.vector.second, other.vector.second) ?? -1) >= 0.48
                }) else { continue }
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

    public static func analyze(_ source: Meeting, vault: NotebookVault, directory: [KnownVoice],
        personal: UUID?, enhanced: Bool, backend: TurnBackend, timelines: [UUID: RecordingEdit],
        answers: [UUID: Answer] = [:], scope: Scope? = nil, detectNoise: Bool = true, progress: NotebookIntelligence.Progress) async throws -> (Meeting, Self) {
        try await analyzeWithProgress(source, vault: vault, directory: directory, personal: personal, enhanced: enhanced,
            backend: backend, timelines: timelines, answers: answers, scope: scope, detectNoise: detectNoise) { await progress($0.status) }
    }

    @concurrent public static func analyzeWithProgress(_ source: Meeting, vault: NotebookVault, directory: [KnownVoice],
        personal: UUID?, enhanced: Bool, backend: TurnBackend, timelines: [UUID: RecordingEdit],
        answers: [UUID: Answer] = [:], scope: Scope? = nil, detectNoise: Bool = true,
        progress: @Sendable (Phase) async -> Void) async throws -> (Meeting, Self) {
        let primary = try TurnExtractor(backend: backend)
        let verifier = try TurnExtractor(verify: true, backend: backend)
        let detector = try SoloSpeech()
        var clean = source
        let selection = scope ?? Scope(contacts: source.voiceContactIDs)
        clean.voiceContactIDs = selection.contacts
        clean.prepareRecognition(directory: directory, personal: personal)
        let roster = clean.matchingContacts(directory)
        let profiles = try TurnReview.profiles(roster, primary: primary, verifier: verifier)
        var origins = timelines
        if let edit = clean.recordingEdit { origins[clean.id] = edit }
        var bank = Bank()
        bank.approvedHere = selection.approvedClips
        for line in clean.utterances where line.voiceReference?.meetingSample == true && !line.overlap {
            bank.approvedHere.insert(line.id)
        }
        var indexed = Set<UUID>()
        var usable = Set<String>()
        for profile in profiles {
            guard let person = roster.first(where: { $0.id == profile.id }) else { continue }
            let key = profile.id.uuidString
            bank.identities[key] = Identity(person.name, contact: person.id, displayName: person.displayName)
            let evidence = (person.evidence ?? [:]).sorted { $0.key < $1.key }.map(\.value).filter(\.ready)
            for (i, vectors) in zip(profile.primary, profile.verifier).enumerated() {
                let pair = Pair(first: vectors.0, second: vectors.1)
                let record = evidence.indices.contains(i) ? evidence[i] : person.referenceSample.flatMap { person.evidence?[$0] }
                if let record {
                    // A local correction overrides the old reference only here.
                    if bank.approvedHere.contains(record.line) { continue }
                    if case .noise = answers[record.line] { continue }
                    indexed.insert(record.line)
                    guard record.condition != .clipped, record.condition != .unusable else { continue }
                    let overlap = VoiceRegrouping.overlappingLines(clean, evidence: [record], timelines: timelines)
                    bank.overlaps[record.line, default: []].formUnion(overlap)
                    bank.sourceIDs[record.line] = Separation.originalSource(record, timelines: origins)
                    bank.local[key, default: []].append((record.line, pair))
                } else { bank.directory[key, default: []].append(pair) }
                usable.insert(key)
            }
        }
        let lines = Dictionary(clean.utterances.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var readers: [URL: TurnAudio] = [:]
        func samples(_ clip: VoiceAudit.Clip, enhanced: Bool) throws -> [Float]? {
            guard let location = VoiceAudit.location(source, clip: clip) else { return nil }
            let url = vault.audio(clip.track, for: location.id, enhanced: enhanced)
            if readers[url] == nil { readers[url] = try TurnAudio(url) }
            guard let reader = readers[url] else { return nil }
            return try VoiceAudit.completeSamples(clip, reader: reader, shift: location.shift)
        }
        for line in clean.utterances {
            try Task.checkCancellation()
            guard let ref = line.voiceReference, !line.overlap, !indexed.contains(line.id) else { continue }
            let owner: Identity
            if let id = ref.contact {
                guard let person = roster.first(where: { $0.id == id }) else { continue }
                owner = Identity(person.name, contact: id, displayName: person.displayName)
            } else {
                guard selection.local?.contains(ref.name) != false || selection.approvedClips.contains(line.id) else { continue }
                owner = Identity(ref.name, contact: nil)
            }
            let lo = line.start + ref.offsets.lowerBound, hi = line.start + ref.offsets.upperBound
            guard lo >= line.start, hi <= line.end + 0.001, hi - lo >= 1.5, hi - lo <= 10.001,
                  let audio = try samples(.init(line: line, range: lo..<hi), enhanced: false),
                  VoiceSignal(audio).reliable,
                  let a = primary.embedding(audio), let b = verifier.embedding(audio) else { continue }
            let pair = Pair(first: a, second: b)
            let evidence = KnownVoice.Evidence(source: clean.id, line: line.id, track: line.track, start: lo,
                                               seconds: hi - lo, enhanced: false)
            bank.overlaps[line.id] = VoiceRegrouping.overlappingLines(clean, evidence: [evidence], timelines: timelines)
            bank.sourceIDs[line.id] = Separation.originalSource(evidence, timelines: origins)
            bank.identities[owner.id] = owner
            bank.local[owner.id, default: []].append((line.id, pair))
        }
        let windows = windows(clean)
        let interval = min(12, max(1, windows.count / 100))
        var readings: [Reading] = []
        for (i, window) in windows.enumerated() {
            try Task.checkCancellation()
            if i % interval == 0 || i+1 == windows.count {
                await progress(.comparing(current: i + 1, total: windows.count))
            }
            guard let line = lines[window.id] else { continue }
            let length = window.range.upperBound - window.range.lowerBound
            let clean = length >= 2.5 ? try VoiceAudit.crop(window, in: source, vault: vault, enhanced: false,
                                                          readers: &readers, detector: detector) : nil
            let clip = clean ?? window
            guard let pcm = try samples(clip, enhanced: false) else { continue }
            let alternate = enhanced ? try? samples(clip, enhanced: true) : nil
            guard let probe = try Probe.extract(pcm, alternate: alternate, primary: primary, verifier: verifier) else { continue }
            let rating = VoiceQuality.rank(pcm, embedding: nil, contact: nil, directory: [], source: source.id, line: line.id)
            let suitable = !line.overlap && clean != nil && !rating.issue && clip.range.upperBound - clip.range.lowerBound >= 3
            readings.append(Reading(clip: clip, vector: probe.original,
                                    quality: suitable && probe.enhanced != nil ? rating.score : 0,
                                    strong: line.requiresStrongVoiceMatch || clean == nil || line.unsuitableVoice,
                                    verification: probe.enhanced, requiresVerification: true))
        }
        try Task.checkCancellation()
        await progress(.organizing)
        var reviewRanks: [UUID: Bank.Ranking] = [:]
        let resolved = try resolve(clean, readings: readings, bank: bank, personal: personal,
                                   answers: answers, missing: roster.count - usable.count) { reviewRanks = $0 }
        let note = resolved.0
        var report = resolved.1
        report.scope = selection
        report.version = clean.versionNumber
        report.decisions = answers
        if detectNoise {
            let noise = try await BackgroundNoise.detect(note, vault: vault, directory: roster, timelines: timelines)
            let ids = Set(note.utterances.filter { noise[$0.speaker] != nil }.map(\.id))
            report.separateNoise(ids)
        }
        // Noise detection and attribution always see the original acoustic groups.
        // Batching is a review convenience only. Nothing is relabelled until confirmed.
        report.initialVoiceGroupCount = report.voiceGroups.count
        report.prompts = try reviewBatches(report.voiceGroups, readings: readings, rankings: reviewRanks) + report.deferredGroups
        var projected: [UUID: Set<UUID>] = [:]
        if answers.isEmpty {
            let known = Set(clean.utterances.compactMap { $0.voiceReference == nil ? nil : $0.id })
            report.representatives = try anchors(report.voiceGroups, readings: readings,
                                                 rankings: reviewRanks, excluding: known.union(indexed)) { projected[$0] = $1 }
        }
        let pending = Set(report.voiceGroups.flatMap { $0.clips.map(\.id) })
        if !pending.isEmpty {
            report.live = LiveIndex(bank: bank, rows: Dictionary(uniqueKeysWithValues:
                readings.filter { pending.contains($0.clip.id) }.map { ($0.clip.id, $0) }), projected: projected)
        }
        return (note, report)
    }

    // BackgroundNoise identifies entire groups. Keep every decision reversible
    // at turn granularity and never offer a flagged excerpt as training audio.
    mutating func separateNoise(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        prompts = prompts.flatMap { group -> [Prompt] in
            guard group.clips.allSatisfy({ ids.contains($0.id) }) else { return [group] }
            return group.clips.map { Prompt(clips: [$0], quality: -1, candidates: [], suggestedNoise: true) }
        }
    }

    static func resolve(_ clean: Meeting, readings: [Reading], bank: Bank, personal: UUID?,
                        answers: [UUID: Answer], missing: Int,
                        capture: (([UUID: Bank.Ranking]) -> Void)? = nil) throws -> (Meeting, Self) {
        var note = clean
        let byID = Dictionary(uniqueKeysWithValues: readings.map { ($0.clip.id, $0) })
        var named: [String: String] = [:]
        var examples: [String: VoiceAudit.Clip] = [:]
        var counts: [String: Int] = [:]
        var assigned = Set<UUID>()
        // Do not let names, rankings or already answered examples define the acoustic groups.
        var eligible: [Reading] = []
        var brief: [Reading] = []
        for line in clean.utterances {
            guard !line.overlap, answers[line.id] == nil, let item = byID[line.id] else { continue }
            if line.requiresStrongVoiceMatch || item.length < 1.5 || (item.requiresVerification && item.verification == nil) {
                brief.append(item)
            } else {
                eligible.append(item)
            }
        }
        let acoustic = try groups(eligible)
        var rankings: [UUID: Bank.Ranking] = [:]
        let cache = Separation.Cache()
        for item in eligible + brief {
            try Task.checkCancellation()
            rankings[item.clip.id] = bank.rank(item, cache: cache)
        }
        capture?(rankings)
        let groupable = Set(eligible.map { $0.clip.id })
        var targets: [UUID: String] = [:]
        var prompts: [Prompt] = []
        var noise: String?
        var noiseCount = 0
        for line in clean.utterances {
            try Task.checkCancellation()
            let item = byID[line.id]
            let clip = item?.clip ?? VoiceAudit.Clip(line: line, range: line.start..<min(line.end, line.start + 10))
            let scores = rankings[line.id]
            let identity: Identity?
            switch answers[line.id] {
            case .noise:
                if noise == nil {
                    noise = note.addSpeaker()
                    note.speakers[note.speakers.count - 1].isNoise = true
                }
                targets[line.id] = noise
                noiseCount += 1
                continue
            case .person(let person): identity = person
            case nil: identity = line.overlap ? nil : scores?.winner.flatMap { bank.identities[$0] }
            }
            if let person = identity {
                if named[person.id] == nil {
                    let id = note.addSpeaker(name: person.name, isMe: personal != nil && person.contact == personal)
                    note.rename(id, to: person.name, voiceID: person.contact)
                    named[person.id] = id
                }
                guard let id = named[person.id] else { continue }
                targets[line.id] = id
                assigned.insert(line.id)
                counts[id, default: 0] += 1
                if (examples[id].flatMap({ byID[$0.id]?.quality }) ?? -1) < (item?.quality ?? 0) { examples[id] = clip }
            } else if !groupable.contains(line.id) {
                // Too short, overlapping, or unavailable. Don't invent a shared voice.
                prompts.append(Prompt(clips: [clip], quality: -1, candidates: []))
            }
        }
        var clustered: [Prompt] = []
        for group in acoustic {
            try Task.checkCancellation()
            var pending: [Reading] = []
            for item in group where !assigned.contains(item.clip.id) {
                if rankings[item.clip.id]?.conflict == true {
                    var conflict = Prompt(clips: [item.clip], quality: -1, candidates: [])
                    conflict.conflictingAudio = true
                    clustered.append(conflict)
                } else { pending.append(item) }
            }
            guard !pending.isEmpty else { continue }
            let candidates = shortlist(pending.map { rankings[$0.clip.id]?.scores ?? [] })
            func supports(_ item: Reading, _ candidate: Candidate) -> Bool {
                rankings[item.clip.id]?.scores.contains { $0.id == candidate.id && $0.qualifies } == true
            }
            // The first turn is the one the user hears, labels and may enroll.
            if let best = candidates.first, let i = pending.firstIndex(where: { supports($0, best) }) {
                pending.swapAt(0, i)
            }
            let anchor = pending[0]
            let quality = rankings[anchor.clip.id]?.splitLeaders == true ? 0 : anchor.quality
            var prompt = Prompt(clips: pending.map(\.clip), quality: quality, candidates: candidates)
            prompt.unsupportedCandidates = Set(candidates.filter { !supports(anchor, $0) }.map(\.id))
            clustered.append(prompt)
        }
        clustered.sort {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.quality != $1.quality { return $0.quality > $1.quality }
            return $0.clip.range.lowerBound < $1.clip.range.lowerBound
        }
        prompts = clustered + prompts
        for (index, group) in prompts.enumerated() {
            let destination = note.addSpeaker()
            note.speakers[note.speakers.count - 1].pendingVoice = index + 1
            for clip in group.clips { targets[clip.id] = destination }
        }
        for i in note.utterances.indices {
            let line = note.utterances[i]
            guard let id = targets[line.id] else { throw VoiceError.invalidAudio }
            note.utterances[i].speaker = id
            if assigned.contains(line.id) {
                if line.requiresStrongVoiceMatch { note.utterances[i].shortAttribution = .verified }
                if answers[line.id] != nil { note.utterances[i].reviewedSpeaker = id }
            } else if id != noise && line.isShortTurnCandidate {
                note.utterances[i].shortAttribution = .unassigned
            }
        }
        let details = counts.compactMap { id, count -> Person? in
            guard let example = examples[id] else { return nil }
            return Person(id: id, name: note.label(id), count: count, example: example)
        }.sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
        return (note, Self(people: details, prompts: prompts, checked: readings.count, assignedIDs: assigned,
                           excluded: noiseCount, missingProfiles: missing,
                           total: clean.utterances.count))
    }
}

extension Meeting {
    /// Capture legacy, explicitly selected positive audio once. Later changes to
    /// a row's predicted speaker must never change the owner of that recording.
    public func sampleReferences(directory: [KnownVoice], personal: UUID?) -> [UUID: Utterance.VoiceReference] {
        let selected = meetingVoiceSamples ?? []
        var refs: [UUID: Utterance.VoiceReference] = [:]
        for line in utterances {
            if let existing = line.voiceReference { refs[line.id] = existing; continue }
            guard selected.contains(line.id) || (line.reviewExcerpt != nil && line.reviewedSpeaker == line.speaker),
                  !line.unsuitableVoice, let speaker = speaker(line.speaker), speaker.isIndividual else { continue }
            let contact = speaker.confirmedVoiceID ?? (speaker.isMe ? personal : nil)
            guard let name = speaker.name.nonEmpty ?? directory.first(where: { $0.id == contact })?.name else { continue }
            refs[line.id] = .init(name: name, contact: contact,
                                  offsets: line.reviewExcerpt ?? 0..<min(10, line.end - line.start))
        }
        return refs
    }

    mutating func prepareRecognition(directory: [KnownVoice], personal: UUID?) {
        let references = sampleReferences(directory: directory, personal: personal)
        // Keep the existing written recap readable when p1, p2, ... are recycled.
        recap.overview = render(recap.overview)
        for i in recap.items.indices {
            recap.items[i].body = render(recap.items[i].body)
            if let owner = recap.items[i].owner {
                recap.items[i].body = label(owner) + " · " + recap.items[i].body
                recap.items[i].owner = nil
            }
        }
        discardLegacyUndo()
        voiceChecks = nil
        splitSuggestion = nil
        speakers.removeAll()
        meetingVoiceSamples = nil
        confirmedVoiceExamples = nil
        for i in utterances.indices {
            utterances[i].voiceReference = references[utterances[i].id]
            utterances[i].speaker = ""
            utterances[i].reviewedSpeaker = nil
            utterances[i].voiceIssue = nil
            utterances[i].shortAttribution = nil
            utterances[i].reviewExcerpt = nil
        }
    }
}
