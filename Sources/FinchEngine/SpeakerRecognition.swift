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
    }

    public struct Prompt: Identifiable, Sendable {
        public enum Kind: Sendable, CaseIterable { case one, multiple, newVoice, insufficient }
        public let clips: [VoiceAudit.Clip]
        public var clip: VoiceAudit.Clip { clips[0] }
        public var id: UUID { clip.id }
        public var count: Int { clips.count }
        public let quality: Int
        public let candidates: [Candidate]
        public var suggestedNoise = false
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
    public let checked: Int
    public let assignedIDs: Set<UUID>
    public var assigned: Int { assignedIDs.count }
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
        var identities: [String: Identity] = [:]
        var overlaps: [UUID: Set<UUID>] = [:]

        func rank(_ item: Reading) -> (winner: String?, candidates: [Candidate]) {
            var all = directory
            for (id, entries) in local {
                let others = entries.filter {
                    $0.0 != item.clip.id && overlaps[$0.0]?.contains(item.clip.id) != true
                }.map(\.1)
                if !others.isEmpty { all[id, default: []].append(contentsOf: others) }
            }
            let decision = MeetingVoiceIndex.decision(item.vector, bank: all, duration: item.length,
                                                       shortTurn: item.strong)
            if let winner = decision.winner { return (winner, []) }
            // Use the same top-three means as the two independent decision gates.
            // Similarities are not probabilities. Weak scores can only suggest a question.
            let candidates = all.compactMap { id, samples -> Candidate? in
                func score(_ select: (Pair) -> [Float]) -> Float {
                    let top = samples.compactMap { VoiceQuality.cosine(select($0), select(item.vector)) }
                        .sorted(by: >).prefix(3)
                    return top.reduce(0, +) / Float(max(1, top.count))
                }
                let a = score { $0.first }, b = score { $0.second }
                guard a >= 0.42 || b >= 0.36, let identity = identities[id] else { return nil }
                return Candidate(person: identity, primary: a, verifier: b)
            }.sorted {
                let left = $0.primary + $0.verifier, right = $1.primary + $1.verifier
                return left == right ? $0.id < $1.id : left > right
            }
            return (nil, candidates)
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
        var bank = Bank()
        var indexed = Set<UUID>()
        for profile in profiles {
            guard let person = roster.first(where: { $0.id == profile.id }) else { continue }
            let key = profile.id.uuidString
            bank.identities[key] = Identity(person.name, contact: person.id, displayName: person.displayName)
            let evidence = (person.evidence ?? [:]).sorted { $0.key < $1.key }.map(\.value).filter(\.ready)
            for (i, vectors) in zip(profile.primary, profile.verifier).enumerated() {
                let pair = Pair(first: vectors.0, second: vectors.1)
                let record = evidence.indices.contains(i) ? evidence[i] : person.referenceSample.flatMap { person.evidence?[$0] }
                if let record {
                    let overlap = VoiceRegrouping.overlappingLines(clean, evidence: [record], timelines: timelines)
                    bank.overlaps[record.line, default: []].formUnion(overlap)
                    indexed.insert(record.line)
                    bank.local[key, default: []].append((record.line, pair))
                } else { bank.directory[key, default: []].append(pair) }
            }
        }
        let lines = Dictionary(clean.utterances.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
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
                  let (pair, _) = try extract(.init(line: line, range: lo..<hi)) else { continue }
            let evidence = KnownVoice.Evidence(source: clean.id, line: line.id, track: line.track, start: lo,
                                               seconds: hi - lo, enhanced: enhanced)
            bank.overlaps[line.id] = VoiceRegrouping.overlappingLines(clean, evidence: [evidence], timelines: timelines)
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
            let clean = length >= 2.5 ? try VoiceAudit.crop(window, in: source, vault: vault, enhanced: enhanced,
                                                          readers: &readers, detector: detector) : nil
            let clip = clean ?? window
            guard let (pair, pcm) = try extract(clip) else { continue }
            let rating = VoiceQuality.rank(pcm, embedding: nil, contact: nil, directory: [], source: source.id, line: line.id)
            let suitable = !line.overlap && clean != nil && !rating.issue && clip.range.upperBound - clip.range.lowerBound >= 3
            readings.append(Reading(clip: clip, vector: pair, quality: suitable ? rating.score : 0,
                                    strong: line.requiresStrongVoiceMatch || clean == nil || line.unsuitableVoice))
        }
        try Task.checkCancellation()
        await progress(.organizing)
        let resolved = try resolve(clean, readings: readings, bank: bank, personal: personal,
                                         answers: answers, missing: roster.count - profiles.count)
        let note = resolved.0
        var report = resolved.1
        report.scope = selection
        report.version = clean.versionNumber
        report.decisions = answers
        if detectNoise {
            let noise = try await BackgroundNoise.detect(note, vault: vault, directory: roster, timelines: timelines)
            let ids = Set(note.utterances.filter { noise[$0.speaker] != nil }.map(\.id))
            for i in report.prompts.indices where ids.contains(report.prompts[i].id) {
                report.prompts[i].suggestedNoise = true
            }
        }
        return (note, report)
    }

    static func resolve(_ clean: Meeting, readings: [Reading], bank: Bank, personal: UUID?,
                        answers: [UUID: Answer], missing: Int) throws -> (Meeting, Self) {
        var note = clean
        let byID = Dictionary(uniqueKeysWithValues: readings.map { ($0.clip.id, $0) })
        var named: [String: String] = [:]
        var examples: [String: VoiceAudit.Clip] = [:]
        var counts: [String: Int] = [:]
        var assigned = Set<UUID>()
        var unverified: [Reading] = []
        var candidates: [UUID: [Candidate]] = [:]
        var targets: [UUID: String] = [:]
        var prompts: [Prompt] = []
        var noise: String?
        var noiseCount = 0
        for line in clean.utterances {
            try Task.checkCancellation()
            let item = byID[line.id]
            let clip = item?.clip ?? VoiceAudit.Clip(line: line, range: line.start..<min(line.end, line.start + 10))
            let scores = item.map { bank.rank($0) }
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
            } else if let item, !line.overlap {
                unverified.append(item)
                candidates[line.id] = scores?.candidates
            } else {
                // Too short, overlapping, or unavailable. Don't invent a shared voice.
                prompts.append(Prompt(clips: [clip], quality: -1, candidates: []))
            }
        }
        var clustered: [Prompt] = []
        // A shared acoustic cluster cannot change a turn's ambiguity category.
        let partitions = Dictionary(grouping: unverified) { item in
            (candidates[item.clip.id] ?? []).map(\.id).sorted()
        }
        for rows in partitions.values {
            for group in try groups(rows) {
                let anchor = group[0]
                clustered.append(Prompt(clips: group.map(\.clip), quality: anchor.quality,
                                        candidates: candidates[anchor.clip.id] ?? []))
            }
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
