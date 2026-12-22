import Foundation

extension Collection where Element == KnownVoice {
    public var enrolledProfiles: [VoiceProfile] {
        flatMap { person in person.samples.map { VoiceProfile(id: person.id, embedding: $0) } }
    }

    public var voiceProfiles: [VoiceProfile] {
        flatMap { person -> [VoiceProfile] in
            var profiles = person.samples.map { VoiceProfile(id: person.id, embedding: $0) }
            // Keep the entire correction history to one extra vote so a run
            // of similar meetings cannot outweigh explicit enrollment.
            if let learned = person.corrections, let center = VoiceMatcher.pooled(learned.map(\.vector)) {
                profiles.append(VoiceProfile(id: person.id, embedding: center))
            }
            return profiles
        }
    }
}

extension KnownVoice {
    /// Associate each vote with its meeting and sampled utterances. A
    /// reusable speaker number such as p1 cannot identify an observation.
    @discardableResult
    public mutating func learn(from samples: [[Float]], source: UUID, lines: Set<UUID> = [],
                               originals: [VoiceProfile]) -> Bool {
        guard let vector = VoiceMatcher.correction(samples, for: id, originals: originals),
              !self.samples.contains(vector) else { return false }
        var history = corrections ?? []
        guard !history.contains(where: {
            $0.vector == vector || ($0.source == source && (lines.isEmpty || !$0.lines.isDisjoint(with: lines)))
        }) else { return false }
        history.append(Correction(source: source, lines: lines, vector: vector))
        corrections = Array(history.suffix(6))
        return true
    }
}

extension Speaker {
    public mutating func suggestVoice(_ contact: KnownVoice, similarity: Float?) {
        guard needsName else { return }
        suggestedName = contact.name
        voiceSuggestion = true
        suggestedVoiceID = contact.id
        var detail = similarity == nil ? String(localized: "Reference voice match · unconfirmed")
            : String(localized: "Similar to a voice you saved")
        if let department = contact.department?.nonEmpty { detail += " · " + department }
        if let similarity {
            detail += " · " + String(format: String(localized: "Cosine similarity %.2f"), Double(similarity))
        }
        suggestionReason = detail
    }
}

public struct SpeakerCue: Sendable {
    public let time: Double
    public let name: String
    public init(time: Double, name: String) {
        self.time = time
        self.name = name
    }
}

public struct TranscriptDraft: Sendable {
    public let speakers: [Speaker]
    public let utterances: [Utterance]
    public let enrollmentVectors: [String: [Float]]
    public var wordTracks: Set<AudioTrack> = []
    public var warnings: [String] = []

    public func applying(to note: Meeting) -> Meeting {
        var result = note
        result.voiceChecks = nil
        result.speakers = speakers
        result.utterances = utterances
        result.duration = max(note.duration, utterances.map(\.end).max() ?? 0)
        for warning in warnings { result.warn(warning) }
        return result
    }
}

enum TranscriptAssembly {
    private struct Key: Hashable {
        let track: AudioTrack
        let label: Int?
    }

    static func assemble(_ note: Meeting, lines: [AudioTrack: [VoiceLine]], identities: [AudioTrack: [VoiceSpeaker]],
                         profiles: [KnownVoice], cues: [SpeakerCue] = []) -> TranscriptDraft {
        var references: [Key: String] = [:]
        var vectors: [String: [Float]] = [:]
        var result = Meeting(title: note.title, origin: note.origin)
        let timeline = AudioTrack.allCases.flatMap { track in
            (lines[track] ?? []).map { (track, $0) }
        }.sorted { $0.1.start < $1.1.start }
        for (track, line) in timeline {
            guard !line.text.trimmed.isEmpty else { continue }
            let key = Key(track: track, label: line.speakerID)
            if references[key] == nil {
                let mine = track == .microphone && note.origin == .call
                let id = result.addSpeaker(isMe: mine)
                references[key] = id
                if let identity = identities[track]?.first(where: { $0.id == line.speakerID }) {
                    if let embedding = identity.embedding { vectors[id] = embedding }
                    if let match = profiles.first(where: { $0.id == identity.profileID }) {
                        result.speakers[result.speakers.endIndex - 1].suggestVoice(match, similarity: identity.similarity)
                    }
                }
            }
            guard let speaker = references[key] else { continue }
            result.utterances.append(Utterance(speaker: speaker, start: line.start, end: line.end,
                                                text: line.text.trimmed, track: track, overlap: line.overlap, modelClip: line.modelClip))
        }
        applyHints(to: &result, invitees: note.invitees, cues: cues)
        return TranscriptDraft(speakers: result.speakers, utterances: result.utterances, enrollmentVectors: vectors)
    }

    /// The roster is never evidence by itself. A direct address or a consistent
    /// active-speaker indicator can offer a suggestion for the user to confirm.
    static func applyHints(to note: inout Meeting, invitees: [String], cues: [SpeakerCue]) {
        var addresses: [String: Set<String>] = [:]
        var signals: [String: [String: Int]] = [:]
        let names = Dictionary(grouping: invitees.filter { !$0.trimmed.isEmpty }) {
            String($0.split(separator: " ").first ?? "").normalized
        }
        for (i, line) in note.utterances.enumerated() where !line.overlap && !line.requiresStrongVoiceMatch {
            if line.track == .system {
                for cue in cues where line.start <= cue.time && cue.time <= line.end {
                    signals[line.speaker, default: [:]][cue.name, default: 0] += 1
                }
            }
            guard i > 0 else { continue }
            let prior = note.utterances[i - 1]
            guard prior.speaker != line.speaker, line.start - prior.end < 4,
                  line.start - prior.end >= -0.5, prior.text.trimmed.last.map({ "?？".contains($0) }) == true,
                  let first = prior.text.split(maxSplits: 1, whereSeparator: { ",，".contains($0) }).first,
                  let candidates = names[String(first).trimmed.normalized], candidates.count == 1 else { continue }
            addresses[line.speaker, default: []].insert(candidates[0])
        }
        for i in note.speakers.indices where note.speakers[i].needsName && note.speakers[i].suggestedName == nil {
            let id = note.speakers[i].id
            let votes = signals[id] ?? [:]
            if let best = votes.max(by: { $0.value < $1.value }), best.value >= 3, best.value * 5 >= votes.values.reduce(0, +) * 4 {
                note.speakers[i].suggestedName = best.key
                note.speakers[i].suggestionReason = String(localized: "The call app highlighted this speaker")
            } else if let hints = addresses[id], hints.count == 1 {
                note.speakers[i].suggestedName = hints.first
                note.speakers[i].suggestionReason = String(localized: "Someone addressed this person just before they replied")
            }
        }
    }
}

public enum SpeechEngine: String, Sendable, CaseIterable, Identifiable {
    case apple = "Apple Speech"
    case parakeet = "Parakeet multilingual"
    public var id: String { rawValue }
}

public struct FileTranscriber: Sendable {
    let voices: VoiceEngine

    public init(voices: VoiceEngine) { self.voices = voices }

    public func process(
        _ note: Meeting, vault: NotebookVault, engine: SpeechEngine, settings: SpeechSettings,
        separateSpeakers: Bool, profiles: [KnownVoice], cues: [SpeakerCue] = [],
        removeEcho: Bool = false, enhancedText: Bool = false, enhancedVoices: Bool = false,
        progress: NotebookIntelligence.Progress = { _ in }
    ) async throws -> TranscriptDraft {
        try await assemble(note, vault: vault, engine: engine, settings: settings, wordTracks: [], separateSpeakers: separateSpeakers,
                           profiles: profiles, cues: cues, removeEcho: removeEcho, enhancedText: enhancedText,
                           enhancedVoices: enhancedVoices, progress: progress)
    }

    /// Keep model text and timestamps. When enabled, one local voice analysis
    /// per track can link speakers across otherwise independent audio requests.
    public func refine(
        _ note: Meeting, vault: NotebookVault, separateSpeakers: Bool, profiles: [KnownVoice],
        cues: [SpeakerCue] = [], removeEcho: Bool = false, wordTracks: Set<AudioTrack> = [],
        enhancedVoices: Bool = false, progress: NotebookIntelligence.Progress = { _ in }
    ) async throws -> TranscriptDraft {
        try await assemble(note, vault: vault, engine: nil, settings: SpeechSettings(), wordTracks: wordTracks, separateSpeakers: separateSpeakers,
                           profiles: profiles, cues: cues, removeEcho: removeEcho, enhancedText: false,
                           enhancedVoices: enhancedVoices, progress: progress)
    }

    private func assemble(
        _ note: Meeting, vault: NotebookVault, engine: SpeechEngine?, settings: SpeechSettings, wordTracks: Set<AudioTrack>,
        separateSpeakers: Bool, profiles: [KnownVoice], cues: [SpeakerCue], removeEcho: Bool,
        enhancedText: Bool, enhancedVoices: Bool,
        progress: NotebookIntelligence.Progress
    ) async throws -> TranscriptDraft {
        var all: [AudioTrack: [VoiceLine]] = [:]
        var identities: [AudioTrack: [VoiceSpeaker]] = [:]
        var warnings: [String] = []
        guard !note.tracks.isEmpty else { throw IntelligenceFailure.noAudio }
        for track in note.tracks {
            try Task.checkCancellation()
            let rendered = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhancedText)
            defer { rendered.cleanUp() }
            let file = rendered.url
            let label = switch track {
            case .imported: String(localized: "recording")
            case .system: String(localized: "call audio")
            case .microphone: String(localized: "microphone")
            }
            if engine != nil { await progress(String(format: String(localized: "Transcribing %@"), "\(label)")) }
            let text: [VoiceText]
            var original: [VoiceLine] = []
            switch engine {
            case .apple:
                let segments = try await LocalSpeech.transcribe(file: file, source: track == .microphone ? .microphone : .system,
                                                               settings: settings)
                text = segments.map { VoiceText(start: $0.start, end: $0.end, text: $0.text) }
            case .parakeet:
                text = try await voices.transcribe(file)
            case nil:
                let turns = note.utterances.filter { $0.track == track }
                let speakers = Dictionary(uniqueKeysWithValues: note.speakers.enumerated().map { ($1.id, $0 + 1) })
                text = turns.map { VoiceText(start: $0.start, end: $0.end, text: $0.text) }
                original = turns.map { VoiceLine(start: $0.start, end: $0.end, text: $0.text,
                                                 speakerID: speakers[$0.speaker], overlap: $0.overlap, modelClip: $0.modelClip) }
            }
            var analysis = VoiceAnalysis(speakers: [], turns: [])
            if separateSpeakers && !(track == .microphone && note.origin == .call) && !text.isEmpty {
                await progress(String(format: String(localized: "Identifying voices in %@"), "\(label)"))
                do {
                    let voicesFile = try await AudioFiles.resolved(note, track: track, vault: vault, enhanced: enhancedVoices)
                    defer { voicesFile.cleanUp() }
                    let voicesURL = voicesFile.url
                    analysis = try await voices.diarize(voicesURL, profiles: note.matchingContacts(profiles).enrolledProfiles)
                } catch {
                    try Task.checkCancellation()
                    warnings.append(String(format: String(localized: "Speaker separation for %@ was unavailable. %@"), "\(label)", "\(error.localizedDescription)"))
                }
            }
            identities[track] = analysis.speakers
            var lines = engine == nil && analysis.turns.isEmpty ? original : analysis.attribute(text)
            if engine == nil && !analysis.turns.isEmpty {
                lines = analysis.alignModelLines(original, attributed: lines, profiles: note.matchingContacts(profiles).enrolledProfiles)
            }
            if engine != nil && text.isEmpty {
                warnings.append(String(localized: "No transcript for this track. Audio retained for review: ") + label)
            }
            all[track] = engine == .parakeet || wordTracks.contains(track) ? VoiceLine.grouped(lines) : lines
        }
        if removeEcho, let mic = all[.microphone], let system = all[.system] {
            all[.microphone] = VoiceLine.removingEcho(microphone: mic, remote: system)
        }
        var result = TranscriptAssembly.assemble(note, lines: all, identities: identities, profiles: profiles, cues: cues)
        if engine == nil { result.reconcileSuggestions(from: note) }
        try Task.checkCancellation()
        guard !result.utterances.isEmpty else { throw IntelligenceFailure.noContent }
        result.warnings = warnings
        return result
    }
}
