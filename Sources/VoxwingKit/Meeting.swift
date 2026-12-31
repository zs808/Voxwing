import Foundation

public enum MeetingOrigin: String, Codable, Sendable {
    case call, room, imported, note, sample
}

public enum MeetingState: String, Codable, Sendable {
    case recording, interrupted, ready
}

public enum AudioTrack: String, Codable, CaseIterable, Sendable {
    case microphone, system, imported
    public var filename: String { rawValue + ".caf" }
}

public struct Speaker: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var suggestedName: String?
    public var suggestionReason: String?
    public var voiceSuggestion: Bool? {
        didSet { if voiceSuggestion != true { suggestedVoiceID = nil } }
    }
    /// Local directory identity, independent of the displayed name and its question mark.
    public var suggestedVoiceID: UUID?
    /// An explicit directory selection survives clearing the provisional hint.
    public var confirmedVoiceID: UUID?
    public var color: Int
    /// Zero denotes turns without enough audio to cluster.
    public var pendingVoice: Int?
    public var isMe: Bool
    // Optional on disk so pre-existing notes and transcript revisions decode unchanged.
    private var markedNoise: Bool?
    private var markedMixed: Bool?
    public private(set) var automaticNoiseGapDB: Int?
    public var isNoise: Bool {
        get { markedNoise == true }
        set {
            automaticNoiseGapDB = nil
            markedNoise = newValue ? true : nil
            if newValue { markedMixed = nil }
        }
    }

    /// Preserve the previous name and hints for a reversible classification.
    /// Individual turns can still be identified by their own audio.
    public var isMixed: Bool {
        get { markedMixed == true }
        set {
            if newValue { restoreFromNoise() }
            markedMixed = newValue ? true : nil
        }
    }

    public var isIndividual: Bool { !isNoise && !isMixed }

    public var canDetectNoise: Bool {
        needsName && suggestedName == nil && voiceSuggestion != true && markedNoise == nil
    }

    /// An explicit false exempts this group from later scans of the same audio.
    public mutating func restoreFromNoise() {
        guard isNoise else { return }
        markedNoise = false
        automaticNoiseGapDB = nil
    }

    public mutating func markBackgroundNoise(gapDB: Int) {
        guard canDetectNoise else { return }
        markedNoise = true
        automaticNoiseGapDB = gapDB
    }

    mutating func copyClassification(from source: Speaker) {
        markedNoise = source.markedNoise
        markedMixed = source.markedMixed
        automaticNoiseGapDB = source.automaticNoiseGapDB
    }

    public var label: String {
        if let number = pendingVoice, name.isEmpty, !isMixed, !isNoise {
            return number == 0 ? String(localized: "Insufficient audio")
                : String(format: String(localized: "Pending voice %lld"), number)
        }
        if isMixed { return String(format: String(localized: "Mixed group %@"), "\(color + 1)") }
        if !name.isEmpty { return name }
        return isMe ? String(localized: "You") : String(format: String(localized: "Speaker %@"), "\(color + 1)")
    }
    public var needsName: Bool { name.isEmpty && !isMe && isIndividual }
    /// A provisional voice match is still an anonymous label. Keep manually
    /// reviewed names and non-voice participant hints out of audio comparisons.
    public var canAlignByVoice: Bool { needsName && (suggestedName == nil || voiceSuggestion == true) }
    public var token: String { "[[\(id)]]" }

    public init(id: String, name: String, color: Int, isMe: Bool = false) {
        self.id = id
        self.name = name
        self.color = color
        self.isMe = isMe
    }
}

public struct Utterance: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var speaker: String
    public var start: Double
    public var end: Double
    public var text: String
    public var track: AudioTrack
    public var overlap: Bool
    /// A local listening decision. Fast exchanges need the same exclusion
    /// from enrollment as overlap, without claiming simultaneous speech.
    public enum VoiceIssue: String, Codable, Sendable { case different, overlap, exchange, unclear }
    public var voiceIssue: VoiceIssue?
    /// Offsets from this turn's start. Only the audio actually heard in
    /// review can be positive or negative evidence for this meeting.
    public var reviewExcerpt: Range<Double>?
    /// The owner of an explicitly saved sample is independent of subsequent recognition.
    public struct VoiceReference: Codable, Equatable, Sendable {
        public let name: String
        public let contact: UUID?
        public let offsets: Range<Double>
        /// Older references keep their original scoring rules.
        public let meetingSample: Bool?
        public init(name: String, contact: UUID?, offsets: Range<Double>, meetingSample: Bool? = nil) {
            self.meetingSample = meetingSample
            self.name = name
            self.contact = contact
            self.offsets = offsets
        }
    }
    public var voiceReference: VoiceReference?
    public var unsuitableVoice: Bool { overlap || voiceIssue != nil }
    public var edited: Bool
    /// A speaker confirmation alone is not a text edit and must not disable the recording workflow.
    public var reviewedSpeaker: String?
    /// Keep the original group for editing, audio lookup and undo. A short
    /// reply needs independent evidence before we expose that group's name.
    public enum ShortAttribution: String, Codable, Sendable { case verified, unassigned }
    public var shortAttribution: ShortAttribution?

    // Compare endpoints so 0.8–2.3 s stays on the 1.5-second boundary.
    private var briefAudio: Bool { end > start && end < start + 1.5 }

    /// Text length changes attribution in the transcript and recap only.
    /// A dense transcript does not give the voice models more audio.
    public var requiresStrongVoiceMatch: Bool {
        shortAttribution == .unassigned || briefAudio || isStandaloneReply
    }

    public var isShortTurnCandidate: Bool {
        if shortAttribution == .unassigned { return true }
        if briefAudio {
            // Count spoken letters and numbers, ignoring punctuation, whitespace
            // and transcription placeholders. Stop at the third character.
            let spoken = text.contains("听不清")
                ? text.replacing(/\[听不清\]|［听不清］|【听不清】/, with: "") : text
            var count = 0
            for character in spoken where character.isLetter || character.isNumber {
                count += 1
                if count > 2 { break }
            }
            if count <= 2 { return true }
        }
        return isStandaloneReply
    }

    /// The vocabulary applies to the entire line, regardless of its duration.
    private var isStandaloneReply: Bool {
        var words = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "嗯", "哦", "好", "是", "的", "听", "不", "清":
                words.unicodeScalars.append(scalar)
            case "[", "［", "【": words.append("[")
            case "]", "］", "】": words.append("]")
            case "，", "。", "！", "？", "、", "…", "～", "—", "；", "：", "“", "”", "‘", "’",
                 ",", ".", "!", "?", "~", ";", ":", "\"", "'", "·": continue
            default:
                if !scalar.properties.isWhitespace { return false }
            }
        }
        return !words.isEmpty && words.wholeMatch(of: /(?:嗯|哦|好|是的|\[听不清\])+/) != nil
    }
    /// Per-track request index for aligning anonymous speakers. Absent in older libraries.
    public var modelClip: Int?

    public init(id: UUID = UUID(), speaker: String, start: Double, end: Double, text: String,
                track: AudioTrack, overlap: Bool = false, edited: Bool = false, modelClip: Int? = nil) {
        self.id = id
        self.speaker = speaker
        self.start = start.isFinite ? max(0, start) : 0
        self.end = max(self.start, end.isFinite ? end : 0)
        self.text = text
        self.track = track
        self.overlap = overlap
        self.edited = edited
        self.modelClip = modelClip
    }
}

public struct Bookmark: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var time: Double
    public var text: String

    public init(time: Double, text: String) {
        self.id = UUID()
        self.time = max(0, time)
        self.text = text
    }
}

public enum ItemKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case decision, action, question, topic, risk
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .decision: String(localized: "Decisions")
        case .action: String(localized: "Next steps")
        case .question: String(localized: "Open questions")
        case .topic: String(localized: "Highlights")
        case .risk: String(localized: "Risks")
        }
    }
}

public struct RecapItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var kind: ItemKind
    public var body: String
    public var owner: String?
    public var citation: UUID?
    public var due: String
    public var done: Bool

    public init(kind: ItemKind, body: String, owner: String? = nil, citation: UUID? = nil,
                due: String = "", done: Bool = false) {
        self.id = UUID()
        self.kind = kind
        self.body = body
        self.owner = owner
        self.citation = citation
        self.due = due
        self.done = done
    }
}

public struct Recap: Codable, Equatable, Sendable {
    public var overview: String
    public var items: [RecapItem]
    public var generatedBy: String
    /// Previously saved summaries can still display the style chosen by older versions.
    public var automaticTemplate: String?
    /// Transient suggestion. The caller decides whether to apply it when the recap is saved.
    public var proposedTitle: String?
    private enum CodingKeys: String, CodingKey {
        case overview, items, generatedBy, automaticTemplate, createdAt, includesNotes
    }
    public var createdAt: Date
    /// Keep a notes-derived overview out of subsequent requests that exclude notes.
    public var includesNotes: Bool?
    public var isEmpty: Bool { overview.isEmpty && items.isEmpty }

    public init(overview: String = "", items: [RecapItem] = [], generatedBy: String = "") {
        self.overview = overview
        self.items = items
        self.generatedBy = generatedBy
        createdAt = Date()
    }

    /// Generated text is later rendered against the full meeting. A guessed
    /// code or a literal token in a quote must not link back to excluded noise.
    public mutating func validateMentions(allowed: Set<String>) {
        func validated(_ text: String) -> String {
            guard text.contains("[[") else { return text }
            return text.replacing(/\[\[(p[0-9]+)\]\]/) { match in
                allowed.contains(String(match.output.1)) ? String(match.output.0) : String(localized: "Unknown speaker")
            }
        }
        overview = validated(overview)
        for i in items.indices {
            items[i].body = validated(items[i].body)
            items[i].due = validated(items[i].due)
        }
    }
}

/// Anonymous counts only. Groups are those that survived conflict checks.
public struct SpeakerMergeBreakdown: Codable, Equatable, Sendable {
    public let groups: Int
    public let uncertain: Int
    public let conflicts: Int
    public let skipped: Int

    public init(groups: Int, uncertain: Int, conflicts: Int, skipped: Int) {
        self.groups = groups
        self.uncertain = uncertain
        self.conflicts = conflicts
        self.skipped = skipped
    }
}

/// A summary's identity and citation IDs are only meaningful with the
/// transcript that produced it. A single undo slot preserves that pairing.
public struct TranscriptRevision: Codable, Equatable, Sendable {
    let speakers: [Speaker]
    let utterances: [Utterance]
    let recap: Recap
    let previousRecap: Recap?
    let complete: Bool?
    fileprivate var previousRecapTitle: Meeting.SavedTitle?
    var speakerBreakdown: SpeakerMergeBreakdown?
    fileprivate var missingPieces: [Bool]?
    fileprivate var confirmedVoiceExamples: Set<UUID>?
    fileprivate var meetingVoiceSamples: Set<UUID>?
    fileprivate var regroup: RegroupState?

    fileprivate struct RegroupState: Codable, Equatable, Sendable {
        let checks: [VoiceCheck]?
        let split: SplitSuggestion?
        var audit: [Utterance]?
        var rematch: AuditRematch?
    }
}

/// Local metadata for the current undo slot. Contains no audio or vectors.
public struct AuditRematch: Codable, Equatable, Sendable {
    public let checked: Int
    public let changed: Set<UUID>
    public let uncertain: Set<UUID>
}

public struct Meeting: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String {
        didSet {
            if title != oldValue {
                defaultTitle = nil
                titleIncludesNotes = nil
                previousRecapTitle = nil
                previousTranscript?.previousRecapTitle = nil
            }
        }
    }
    /// Only a known file name or app-supplied placeholder is eligible for unattended renaming.
    /// Older meetings have no provenance and keep their title.
    public var defaultTitle: Bool?
    public private(set) var titleIncludesNotes: Bool?
    fileprivate struct SavedTitle: Codable, Equatable, Sendable {
        let value: String
        let wasDefault: Bool?
        let includesNotes: Bool?
    }
    private var previousRecapTitle: SavedTitle?
    public var startedAt: Date
    /// Retention starts when the recording enters this library, even when
    /// the source file was created years earlier. Absent in older notebooks.
    public var audioImportedAt: Date?
    public var origin: MeetingOrigin
    public var appName: String
    public var calendarTitle: String?
    public var invitees: [String] = []
    /// Nil keeps automatic matching against the directory. An explicit roster
    /// stays local and never grants permission to send reference audio.
    public var voiceContactIDs: Set<UUID>?
    public var voiceChecks: [VoiceCheck]?
    /// Exact preview IDs from name confirmations. Not part of the transcript or exported data.
    public var confirmedVoiceExamples: Set<UUID>?
    /// Explicitly selected utterances only. Embeddings never enter the notebook.
    public var meetingVoiceSamples: Set<UUID>?
    public var duration: Double = 0
    /// Wall-clock time of the first turn in a transcript without a recording.
    /// Utterance offsets, bookmarks and subtitles remain relative to the meeting.
    public var transcriptClockStart: Int?

    public func transcriptTime(_ offset: Double) -> String {
        guard let start = transcriptClockStart, (0..<86_400).contains(start),
              offset.isFinite, (0...1e9).contains(offset) else { return ClockText.time(offset) }
        let clock = (start + Int(offset)) % 86_400
        return String(format: "%02d:%02d:%02d", clock / 3600, clock / 60 % 60, clock % 60)
    }
    public var state: MeetingState = .ready
    /// Deleting audio must not turn unassigned replies back into named speech.
    private var retainedSpeechTiming: Bool?
    public var tracks: [AudioTrack] = [] {
        didSet {
            if tracks.isEmpty && !oldValue.isEmpty && !utterances.isEmpty { retainedSpeechTiming = true }
        }
    }
    public var recordingEdit: RecordingEdit?
    public var splitSuggestion: SplitSuggestion?
    public var continuationOf: UUID?
    public var captureAppID: String?
    public var audioQuality: [String: TrackQuality]?

    public struct TrackQuality: Codable, Equatable, Sendable {
        public let range: Double
        public let quietFraction: Double
        public let enhanced: Bool
        public init(range: Double, quietFraction: Double, enhanced: Bool) {
            self.range = range
            self.quietFraction = quietFraction
            self.enhanced = enhanced
        }
    }
    public var speakers: [Speaker] = []
    public var utterances: [Utterance] = []
    public var bookmarks: [Bookmark] = []
    public var notes = ""
    public var recap = Recap()
    public var previousRecap: Recap?
    public var previousTranscript: TranscriptRevision?
    public private(set) var versions: [Version]?
    public private(set) var currentVersion: Int?
    private var versionDate: Date?
    private var versionKind: Version.Kind?

    public struct Version: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable { case original, transcript, voices, summary, manual }
        public let id: Int
        public let date: Date?
        public let kind: Kind
        public let count: Int
        fileprivate let payload: Data
    }

    private struct Snapshot: Codable {
        let title: SavedTitle
        let transcript: TranscriptRevision
        var contactIDs: Set<UUID>?
        var capturesRoster: Bool?
    }

    public mutating func discardLegacyUndo() {
        previousTranscript = nil
        previousRecap = nil
        previousRecapTitle = nil
    }

    public var currentKind: Version.Kind { versionKind ?? .original }
    public var versionNumber: Int { currentVersion ?? 1 }

    private func snapshot() throws -> Version {
        var state = revision
        state.regroup = .init(checks: voiceChecks, split: splitSuggestion)
        let value = Snapshot(title: SavedTitle(value: title, wasDefault: defaultTitle, includesNotes: titleIncludesNotes),
                             transcript: state, contactIDs: voiceContactIDs, capturesRoster: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        return Version(id: versionNumber, date: versionDate, kind: currentKind, count: utterances.count,
                       payload: try (data as NSData).compressed(using: .lzfse) as Data)
    }

    /// History stays in the encrypted meeting. Never recursively snapshot history or copy audio.
    public mutating func beginVersion(_ kind: Version.Kind) throws {
        let saved = try snapshot()
        currentVersion = max(versionNumber, versions?.map(\.id).max() ?? 0) + 1
        versions = (versions ?? []) + [saved]
        versionDate = Date()
        versionKind = kind
    }

    public mutating func selectVersion(_ number: Int) throws {
        guard var history = versions, let i = history.firstIndex(where: { $0.id == number }) else { return }
        let item = history.remove(at: i)
        let data = try (item.payload as NSData).decompressed(using: .lzfse) as Data
        let state = try PropertyListDecoder().decode(Snapshot.self, from: data)
        let saved = try snapshot()
        var old = state.transcript
        let metadata = old.regroup
        old.regroup = nil
        previousTranscript = old
        restoreTranscript()
        previousTranscript = nil
        title = state.title.value
        if state.capturesRoster == true { voiceContactIDs = state.contactIDs }
        defaultTitle = state.title.wasDefault
        titleIncludesNotes = state.title.includesNotes
        previousRecapTitle = old.previousRecapTitle
        voiceChecks = metadata?.checks
        splitSuggestion = metadata?.split
        versions = history + [saved]
        currentVersion = number
        versionDate = item.date
        versionKind = item.kind
    }
    public var transcriptComplete: Bool?
    public var tags: [String] = []
    public var pinned = false
    public var archived = false
    public var warnings: [String] = []
    public var localOnly = false
    public var shareWithAgents = false
    public var agentReadable: Bool { shareWithAgents && !localOnly && state == .ready }
    public var openActions: [RecapItem] { recap.items.filter { $0.kind == .action && !$0.done } }

    public init(id: UUID = UUID(), title: String, origin: MeetingOrigin, appName: String = "", startedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.origin = origin
        self.appName = appName
        self.startedAt = startedAt
    }

    public func speaker(_ id: String) -> Speaker? { speakers.first { $0.id == id } }
    public var noiseIDs: Set<String> { Set(speakers.lazy.filter(\.isNoise).map(\.id)) }
    public var mixedIDs: Set<String> { Set(speakers.lazy.filter(\.isMixed).map(\.id)) }

    /// A presentation category, never a new person. Re-evaluate old recordings
    /// without writing to them. Text imports have no reliable speech duration.
    public var hasSpeechTiming: Bool {
        transcriptClockStart == nil && (!tracks.isEmpty || retainedSpeechTiming == true)
    }

    public var shortTurnIDs: Set<UUID> {
        unconfirmedTurns { line in
            (!line.edited || line.shortAttribution == .unassigned) && line.isShortTurnCandidate
        }
    }

    /// Keep short audio out of group evidence even when its words are
    /// substantial enough to display the existing speaker.
    public var unconfirmedBriefVoiceIDs: Set<UUID> {
        unconfirmedTurns(matching: \.requiresStrongVoiceMatch)
    }

    private func unconfirmedTurns(matching matches: (Utterance) -> Bool) -> Set<UUID> {
        guard state != .recording, hasSpeechTiming else { return [] }
        let eligible = Set(speakers.lazy.filter { $0.isIndividual && !$0.isMe }.map(\.id))
        return Set(utterances.compactMap { line in
            guard matches(line), eligible.contains(line.speaker),
                  confirmedVoiceExamples?.contains(line.id) != true, meetingVoiceSamples?.contains(line.id) != true,
                  line.reviewedSpeaker != line.speaker, line.shortAttribution != .verified else { return nil }
            return line.id
        })
    }

    public func visibleSpeakers(excluding shorts: Set<UUID>) -> [Speaker] {
        guard hasSpeechTiming, !utterances.isEmpty, state != .recording else { return speakers }
        let active = Set(utterances.lazy.filter { !shorts.contains($0.id) }.map(\.speaker))
        return speakers.filter { active.contains($0.id) }
    }

    public func turnLabel(_ line: Utterance, shorts: Set<UUID>) -> String {
        shorts.contains(line.id) ? String(localized: "Short turn") : label(line.speaker)
    }

    /// Keep the same speaker codes, timestamps and utterance IDs for citations.
    /// Only a saved noise mark affects recaps, never a temporary view filter.
    public var recapSource: Meeting {
        let ignored = noiseIDs
        guard !ignored.isEmpty else { return self }
        var source = self
        source.speakers.removeAll(where: \.isNoise)
        source.utterances.removeAll { ignored.contains($0.speaker) }
        return source
    }
    public func label(_ id: String) -> String { speaker(id)?.label ?? String(localized: "Unknown") }
    public func citation(_ item: RecapItem) -> Utterance? {
        guard let id = item.citation else { return nil }
        return utterances.first { $0.id == id }
    }

    /// Keep a stable token per voice so corrections never rewrite unrelated text.
    @discardableResult
    public mutating func addSpeaker(name: String = "", isMe: Bool = false) -> String {
        // A removed group may come back on undo alongside a new manual speaker.
        let reserved = canUndoRegroup ? previousTranscript?.speakers.map(\.color).max() : nil
        let n = max(speakers.map(\.color).max() ?? -1, reserved ?? -1) + 1
        let id = "p\(n + 1)"
        speakers.append(Speaker(id: id, name: name.trimmed, color: n, isMe: isMe))
        return id
    }

    public mutating func rename(_ id: String, to name: String, voiceID: UUID? = nil) {
        guard let i = speakers.firstIndex(where: { $0.id == id }) else { return }
        voiceChecks?.removeAll { $0.speaker == id }
        let label = String(name.trimmed.prefix(120))
        if label != speakers[i].name || voiceID != nil {
            speakers[i].confirmedVoiceID = label.isEmpty ? nil : voiceID
        }
        speakers[i].name = label
        if !label.isEmpty { speakers[i].pendingVoice = nil }
        speakers[i].suggestedName = nil
        speakers[i].suggestionReason = nil
        speakers[i].voiceSuggestion = nil
    }

    public mutating func applySpeakerMerges(_ merges: [String: String], breakdown: SpeakerMergeBreakdown? = nil,
                                           savePrevious: Bool = true) {
        let protected = mixedIDs.union(utterances.compactMap { meetingVoiceSamples?.contains($0.id) == true ? $0.speaker : nil })
        let merges = protected.isEmpty ? merges : merges.filter { !protected.contains($0.key) && !protected.contains($0.value) }
        guard !merges.isEmpty else { return }
        if savePrevious { saveTranscriptRevision() }
        // Preserve a consistent suggestion regardless of which ID survived.
        // Never resolve contradictory suggestions by dictionary iteration order.
        let hints = Dictionary(grouping: speakers.filter { $0.voiceSuggestion == true }) {
            merges[$0.id] ?? $0.id
        }
        for i in speakers.indices where speakers[i].canAlignByVoice {
            guard let group = hints[speakers[i].id], let hint = group.first else { continue }
            let ids = Set(group.compactMap(\.suggestedVoiceID))
            let consistent = ids.count <= 1 && group.allSatisfy { $0.suggestedName == hint.suggestedName }
            speakers[i].suggestedName = consistent ? hint.suggestedName : nil
            speakers[i].suggestionReason = consistent ? hint.suggestionReason : nil
            speakers[i].voiceSuggestion = consistent ? true : nil
            speakers[i].suggestedVoiceID = consistent ? ids.first : nil
        }
        for (source, target) in merges { mergeSpeaker(source, into: target) }
        if savePrevious { previousTranscript?.speakerBreakdown = breakdown }
    }

    public var speakerBreakdown: SpeakerMergeBreakdown? {
        guard let old = previousTranscript, old.speakers.count > speakers.count,
              let counts = old.speakerBreakdown,
              counts.groups + counts.uncertain + counts.conflicts + counts.skipped == speakers.count else { return nil }
        return counts
    }

    /// Derive the visible change from the undo copy, including for older recordings.
    public var speakerChanges: (before: Int, changed: Int, first: Utterance)? {
        guard let old = previousTranscript, canUndoRegroup || old.speakers.count > speakers.count,
              old.utterances.count == utterances.count else { return nil }
        var first: Utterance?
        var count = 0
        for (prior, current) in zip(old.utterances, utterances) {
            guard prior.id == current.id, prior.text == current.text || (canUndoRegroup && current.edited),
                  prior.start == current.start, prior.end == current.end else { return nil }
            if prior.speaker != current.speaker || prior.shortAttribution != current.shortAttribution {
                if first == nil { first = current }
                count += 1
            }
        }
        guard let first else { return nil }
        var prior = self
        prior.speakers = old.speakers
        prior.utterances = old.utterances
        prior.meetingVoiceSamples = old.meetingVoiceSamples
        prior.confirmedVoiceExamples = old.confirmedVoiceExamples
        return (prior.visibleSpeakers(excluding: prior.shortTurnIDs).count, count, first)
    }

    public mutating func mergeSpeaker(_ source: String, into destination: String) {
        guard source != destination, let old = speaker(source), let new = speaker(destination),
              old.isIndividual, new.isIndividual else { return }
        func replace(_ recap: inout Recap) {
            recap.overview = recap.overview.replacingOccurrences(of: old.token, with: new.token)
            for index in recap.items.indices {
                if recap.items[index].owner == source { recap.items[index].owner = destination }
                recap.items[index].body = recap.items[index].body.replacingOccurrences(of: old.token, with: new.token)
            }
        }
        replace(&recap)
        if previousRecap != nil { replace(&previousRecap!) }
        if new.isMe, meetingVoiceSamples != nil {
            let removed = Set(utterances.lazy.filter { $0.speaker == source }.map(\.id))
            replaceMeetingSamples([], replacing: removed)
        }
        for index in utterances.indices where utterances[index].speaker == source {
            if utterances[index].reviewedSpeaker == source { utterances[index].reviewedSpeaker = destination }
            utterances[index].speaker = destination
        }
        voiceChecks?.removeAll { $0.speaker == source || $0.speaker == destination }
        speakers.removeAll { $0.id == source }
    }

    public mutating func reassign(_ lineID: UUID, to destination: String) {
        guard speaker(destination) != nil, let i = utterances.firstIndex(where: { $0.id == lineID }) else { return }
        let wasUnassigned = utterances[i].isShortTurnCandidate && shortTurnIDs.contains(lineID)
        let source = utterances[i].speaker
        if source != destination {
            utterances[i].voiceReference = nil
            utterances[i].reviewExcerpt = nil
            meetingVoiceSamples?.remove(lineID)
            if meetingVoiceSamples?.isEmpty == true { meetingVoiceSamples = nil }
        }
        utterances[i].speaker = destination
        if utterances[i].voiceIssue == .different { utterances[i].voiceIssue = nil }
        // A text edit alone does not establish a voice reference.
        utterances[i].reviewedSpeaker = destination
        utterances[i].shortAttribution = nil
        voiceChecks?.removeAll { $0.id == lineID }
        utterances[i].edited = true
        // An inferred owner was independent of the hidden original speaker.
        if wasUnassigned { return }
        for index in recap.items.indices where recap.items[index].citation == lineID && recap.items[index].owner == source {
            recap.items[index].owner = destination
        }
        if var previous = previousRecap {
            for index in previous.items.indices where previous.items[index].citation == lineID && previous.items[index].owner == source {
                previous.items[index].owner = destination
            }
            previousRecap = previous
        }
    }

    public func render(_ text: String) -> String {
        guard text.contains("[[") else { return text }
        return text.replacing(/\[\[(p[0-9]+)\]\]/) { label(String($0.output.1)) }
    }

    /// Explicit, local maintenance only. Do not discard a historical transcript
    /// with distinct words, order, timestamps or source tracks. IDs and analysis
    /// flags can differ after regrouping the very same transcript.
    @discardableResult public mutating func pruneDuplicateTranscripts() throws -> Int {
        guard let history = versions, !history.isEmpty else { return 0 }
        let retained = try history.filter { version in
            let data = try (version.payload as NSData).decompressed(using: .lzfse) as Data
            let snapshot = try PropertyListDecoder().decode(Snapshot.self, from: data)
            let old = snapshot.transcript
            guard old.utterances.count == utterances.count else { return true }
            return !zip(old.utterances, utterances).allSatisfy { a, b in
                a.text.utf8.elementsEqual(b.text.utf8) && a.start == b.start && a.end == b.end && a.track == b.track
            }
        }
        if retained.isEmpty { discardVersionHistory() } else { versions = retained }
        return history.count - retained.count
    }

    private mutating func discardVersionHistory() {
        versions = nil
        currentVersion = nil
        versionDate = nil
        versionKind = nil
    }

    mutating func removeHistoryForExport() {
        discardVersionHistory()
        meetingVoiceSamples = nil
        recordingEdit = nil
        splitSuggestion = nil
        captureAppID = nil
        continuationOf = nil
        previousRecap = nil
        previousTranscript = nil
        previousRecapTitle = nil
        defaultTitle = nil
        titleIncludesNotes = nil
    }

    public mutating func replaceRecap(_ newValue: Recap, renamingTo replacement: String? = nil) {
        if newValue != recap { try? beginVersion(.summary) }
        let hasPrevious = !recap.isEmpty
        if hasPrevious { previousRecap = recap }
        previousRecapTitle = nil
        if let replacement = replacement?.nonEmpty, replacement != title {
            let prior = SavedTitle(value: title, wasDefault: defaultTitle, includesNotes: titleIncludesNotes)
            title = String(replacement.prefix(320))
            if replacement == newValue.proposedTitle && newValue.includesNotes == true { titleIncludesNotes = true }
            if hasPrevious { previousRecapTitle = prior }
        }
        recap = newValue
        recap.proposedTitle = nil
    }

    public mutating func restoreRecap() {
        guard let old = previousRecap else { return }
        let people = Set(speakers.map(\.id))
        let lines = Set(utterances.map(\.id))
        guard old.items.allSatisfy({ item in
            (item.owner.map(people.contains) ?? true) && (item.citation.map(lines.contains) ?? true)
        }) else { return }
        previousRecap = recap
        recap = old
        if let prior = previousRecapTitle {
            let current = SavedTitle(value: title, wasDefault: defaultTitle, includesNotes: titleIncludesNotes)
            title = prior.value
            defaultTitle = prior.wasDefault
            titleIncludesNotes = prior.includesNotes
            previousRecapTitle = current
        }
    }

    public mutating func prepareForNewTranscript() {
        if !utterances.isEmpty || !recap.isEmpty { try? beginVersion(.transcript) }
        voiceChecks = nil
        saveTranscriptRevision()
        confirmedVoiceExamples = nil
        meetingVoiceSamples = nil
        recap = Recap()
        previousRecap = nil
        previousRecapTitle = nil
        transcriptComplete = false
        splitSuggestion = nil
        if var edit = recordingEdit {
            for index in edit.pieces.indices { edit.pieces[index].needsText = false }
            recordingEdit = edit
        }
    }

    public mutating func saveTranscriptRevision() {
        if !utterances.isEmpty || !recap.isEmpty { previousTranscript = revision }
    }

    public var canUndoRegroup: Bool { previousTranscript?.regroup != nil }
    public var canUndoAudit: Bool { previousTranscript?.regroup?.audit != nil }
    public var auditRematch: AuditRematch? { previousTranscript?.regroup?.rematch }

    /// Record just the edits in this batch. Undo must not replay those same
    /// confirmations as manual changes made *after* the review.
    public mutating func finishVoiceAudit(_ ids: Set<UUID>) {
        previousTranscript?.regroup?.audit = utterances.filter { ids.contains($0.id) }
    }

    /// Extend the existing review transaction. Keep speaker IDs for undo and
    /// existing summary references, including groups with no remaining turns.
    /// A model assignment never becomes a confirmation or a training sample.
    public mutating func applyAuditRematch(_ targets: [UUID: String], protected: Set<UUID>,
                                          checked: Int, uncertain: Set<UUID>) {
        guard let manual = previousTranscript?.regroup?.audit, auditRematch == nil else { return }
        let manualIDs = Set(manual.map(\.id))
        let people = Set(speakers.filter { $0.isIndividual && !$0.isMe }.map(\.id))
        var changes: [UUID: (from: String, to: String)] = [:]
        var changed = Set<UUID>()
        for i in utterances.indices {
            let line = utterances[i]
            guard let target = targets[line.id], people.contains(target), people.contains(line.speaker),
                  !manualIDs.contains(line.id), !protected.contains(line.id), !line.unsuitableVoice,
                  line.reviewedSpeaker != line.speaker, !line.edited,
                  meetingVoiceSamples?.contains(line.id) != true, confirmedVoiceExamples?.contains(line.id) != true
            else { continue }
            let unassigned = line.isShortTurnCandidate && line.shortAttribution != .verified
            guard line.speaker != target || unassigned else { continue }
            if unassigned { utterances[i].shortAttribution = .verified }
            if !unassigned { changes[line.id] = (line.speaker, target) }
            utterances[i].speaker = target
            changed.insert(line.id)
        }
        func update(_ recap: inout Recap) {
            for i in recap.items.indices {
                guard let id = recap.items[i].citation, let change = changes[id],
                      recap.items[i].owner == change.from else { continue }
                recap.items[i].owner = change.to
            }
        }
        update(&recap)
        if var previous = previousRecap { update(&previous); previousRecap = previous }
        voiceChecks?.removeAll { changed.contains($0.id) }
        finishVoiceAudit(manualIDs.union(changed))
        previousTranscript?.regroup?.rematch = AuditRematch(checked: checked, changed: changed,
                                                            uncertain: uncertain.subtracting(changed))
    }

    public mutating func replaceMeetingSamples(_ selected: Set<UUID>, replacing old: Set<UUID>) {
        for i in utterances.indices where old.contains(utterances[i].id) || selected.contains(utterances[i].id) {
            utterances[i].voiceReference = nil
        }
        var ids = meetingVoiceSamples ?? []
        ids.subtract(old)
        ids.formUnion(selected)
        meetingVoiceSamples = ids.isEmpty ? nil : ids
    }

    public mutating func saveBeforeRegroup() {
        previousTranscript = revision
        previousTranscript?.regroup = .init(checks: voiceChecks, split: splitSuggestion)
    }

    public mutating func restoreTranscript() {
        guard let old = previousTranscript else { return }
        if let audit = old.regroup?.audit {
            undoVoiceAudit(audit, before: old)
            return
        }
        voiceChecks = old.regroup?.checks
        let latest = revision
        previousTranscript = latest
        previousTranscript?.speakerBreakdown = old.speakerBreakdown
        speakers = old.speakers
        utterances = old.utterances
        confirmedVoiceExamples = old.confirmedVoiceExamples
        meetingVoiceSamples = old.meetingVoiceSamples
        recap = old.recap
        previousRecap = old.previousRecap
        previousRecapTitle = old.previousRecapTitle
        transcriptComplete = old.complete
        splitSuggestion = old.regroup?.split
        if old.regroup != nil { keepManualDecisions(from: latest) }
        if var edit = recordingEdit, let missing = old.missingPieces, missing.count == edit.pieces.count {
            for index in edit.pieces.indices { edit.pieces[index].needsText = missing[index] }
            recordingEdit = edit
        }
    }

    /// An audit never replaces the transcript. Undo just the reviewed fields
    /// that still have their applied values, preserving subsequent edits.
    private mutating func undoVoiceAudit(_ applied: [Utterance], before old: TranscriptRevision) {
        let prior = Dictionary(old.utterances.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changes = Dictionary(applied.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reverted = Set<UUID>()
        for i in utterances.indices {
            let line = utterances[i]
            guard let after = changes[line.id], let before = prior[line.id],
                  line.speaker == after.speaker, line.reviewedSpeaker == after.reviewedSpeaker,
                  line.reviewExcerpt == after.reviewExcerpt,
                  line.shortAttribution == after.shortAttribution, line.voiceIssue == after.voiceIssue,
                  meetingVoiceSamples?.contains(line.id) != true, confirmedVoiceExamples?.contains(line.id) != true,
                  speaker(before.speaker) != nil else { continue }
            utterances[i].speaker = before.speaker
            utterances[i].reviewedSpeaker = before.reviewedSpeaker
            utterances[i].shortAttribution = before.shortAttribution
            utterances[i].voiceIssue = before.voiceIssue
            utterances[i].reviewExcerpt = before.reviewExcerpt
            if line.text == after.text { utterances[i].edited = before.edited }
            reverted.insert(line.id)
        }
        func restoreOwners(_ summary: inout Recap, from original: Recap?, fallback: Recap?) {
            let reference = original?.createdAt == summary.createdAt ? original : fallback
            guard let reference, reference.createdAt == summary.createdAt else { return }
            let originalItems = Dictionary(reference.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for i in summary.items.indices {
                let item = summary.items[i]
                guard let id = item.citation, reverted.contains(id), let was = originalItems[item.id],
                      was.citation == id, was.owner == prior[id]?.speaker, item.owner == changes[id]?.speaker,
                      was.owner != item.owner else { continue }
                summary.items[i].owner = was.owner
            }
        }
        restoreOwners(&recap, from: old.recap, fallback: old.previousRecap)
        if var previous = previousRecap {
            restoreOwners(&previous, from: old.previousRecap, fallback: old.recap)
            previousRecap = previous
        }
        for check in old.regroup?.checks ?? [] where reverted.contains(check.id) {
            if voiceChecks == nil { voiceChecks = [] }
            if voiceChecks?.contains(where: { $0.id == check.id }) != true { voiceChecks?.append(check) }
        }
        previousTranscript = nil
    }

    /// A second pass with no changes keeps the old undo slot. A user may
    /// since have confirmed a moved turn, edited text or added a speaker.
    /// Replay those decisions only for regrouping, never for retranscription.
    private mutating func keepManualDecisions(from latest: TranscriptRevision) {
        let samples = latest.meetingVoiceSamples ?? []
        let confirmed = latest.confirmedVoiceExamples ?? []
        let manual = latest.utterances.filter {
            samples.contains($0.id) || confirmed.contains($0.id) ||
                $0.edited || $0.reviewedSpeaker == $0.speaker || $0.voiceIssue != nil
        }
        let owners = Set(manual.map(\.speaker))
        for person in latest.speakers where owners.contains(person.id) {
            if let i = speakers.firstIndex(where: { $0.id == person.id }) {
                if speakers[i].name != person.name { speakers[i] = person }
            } else {
                speakers.append(person)
            }
        }
        let byID = Dictionary(manual.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for i in utterances.indices {
            let prior = utterances[i]
            guard let line = byID[prior.id], line != prior else { continue }
            if line.speaker != prior.speaker { reassign(line.id, to: line.speaker) }
            utterances[i] = line
            voiceChecks?.removeAll { $0.id == line.id }
        }
        confirmedVoiceExamples = latest.confirmedVoiceExamples
        meetingVoiceSamples = latest.meetingVoiceSamples
    }

    private var revision: TranscriptRevision {
        TranscriptRevision(speakers: speakers, utterances: utterances, recap: recap,
                           previousRecap: previousRecap, complete: transcriptComplete, previousRecapTitle: previousRecapTitle,
                           missingPieces: recordingEdit?.pieces.map(\.needsText), confirmedVoiceExamples: confirmedVoiceExamples,
                           meetingVoiceSamples: meetingVoiceSamples)
    }

    public mutating func warn(_ warning: String) {
        if !warning.isEmpty && !warnings.contains(warning) && warnings.count < 30 { warnings.append(warning) }
    }
}

public struct KnownVoice: Identifiable, Codable, Equatable, Sendable {
    /// One vote per explicitly confirmed speaker, independent of how long
    /// they spoke. Never replace the original enrollment or reference audio.
    public struct Correction: Codable, Equatable, Sendable {
        public let source: UUID
        public let lines: Set<UUID>
        public let vector: [Float]
        public var evidence: Evidence?
        public init(source: UUID, lines: Set<UUID>, vector: [Float]) {
            self.source = source
            self.lines = lines
            self.vector = vector
        }

        public func uses(_ meeting: UUID, lines changed: Set<UUID>) -> Bool {
            source == meeting && !lines.isDisjoint(with: changed)
        }
    }

    public var corrections: [Correction]?
    public let id: UUID
    public var name: String
    public var vector: [Float]
    public var department: String?
    public var additionalSamples: [[Float]]?
    /// Indexed by original sample position. Absent for legacy vector-only enrollments.
    public var evidence: [Int: Evidence]?
    public var referenceSample: Int?
    /// Optional audio for one deliberately approved reference, separate from local embeddings.
    public var referenceMP3: Data?
    public var samples: [[Float]] { [vector] + (additionalSamples ?? []) }
    public var displayName: String {
        guard let department = department?.nonEmpty else { return name }
        return name + " · " + department
    }
    public let enrolled: Date

    public init(id: UUID = UUID(), name: String, vector: [Float]) {
        self.id = id
        self.name = name
        self.vector = vector
        enrolled = Date()
    }

    public mutating func appendSample(_ sample: [Float]) {
        guard !samples.contains(sample) else { return }
        additionalSamples = (additionalSamples ?? []) + [sample]
    }

    public mutating func undoCorrection() {
        _ = corrections?.popLast()
        if corrections?.isEmpty == true { corrections = nil }
    }
}

extension String {
    public var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    public var nonEmpty: String? { trimmed.isEmpty ? nil : trimmed }
}

public enum ClockText {
    public static func time(_ seconds: Double) -> String {
        let total = Int(seconds.isFinite ? min(max(seconds, 0), 1e9) : 0)
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    static func subtitle(_ seconds: Double, web: Bool) -> String {
        let millis = Int(((seconds.isFinite ? min(max(seconds, 0), 1e9) : 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", millis / 3_600_000, millis / 60_000 % 60,
                      millis / 1000 % 60, web ? "." : ",", millis % 1000)
    }
}
