import Foundation

/// A proposed reassignment only. Keep private directory identifiers out of exports.
public struct VoiceCheck: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let speaker: String
    public let contact: UUID
    public let primary: Float
    public let verifier: Float

    public init(line: Utterance, contact: UUID, primary: Float, verifier: Float) {
        id = line.id
        speaker = line.speaker
        self.contact = contact
        self.primary = primary
        self.verifier = verifier
    }
}

extension Meeting {
    public mutating func resetVoiceMatches(keepingMixedHints: Bool = false) {
        voiceChecks = nil
        for i in utterances.indices where utterances[i].shortAttribution == .verified {
            utterances[i].shortAttribution = nil
        }
        for i in speakers.indices where speakers[i].voiceSuggestion == true && !(keepingMixedHints && speakers[i].isMixed) {
            speakers[i].suggestedName = nil
            speakers[i].suggestionReason = nil
            speakers[i].voiceSuggestion = nil
        }
    }
}

extension KnownVoice {
    /// Measured recording conditions, not a claim about the room or device.
    public enum RecordingCondition: String, Codable, Sendable, CaseIterable {
        case balanced, quiet, background, tail, clipped, unusable
    }

    /// Keep the pre-enrollment assessment. Comparing a saved clip against
    /// itself later would count it as a duplicate.
    public struct ClipRank: Codable, Equatable, Sendable {
        public let score: Int
        public let issue: Bool
        public let duplicate: Bool

        public init(score: Int, issue: Bool, duplicate: Bool) {
            self.score = score
            self.issue = issue
            self.duplicate = duplicate
        }
    }

    /// Local-only vectors and playback coordinates. Never repurpose these
    /// samples as audio for a remote transcription request.
    public struct Evidence: Codable, Equatable, Sendable {
        public let source: UUID
        public let line: UUID
        public let track: AudioTrack
        public let start: Double
        public let seconds: Double
        public let enhanced: Bool
        public var primary: [Float]?
        public var verifier: [Float]?
        public var rating: ClipRank?
        public var condition: RecordingCondition?

        public init(source: UUID, line: UUID, track: AudioTrack, start: Double, seconds: Double, enhanced: Bool) {
            self.source = source
            self.line = line
            self.track = track
            self.start = start
            self.seconds = seconds
            self.enhanced = enhanced
        }

        public var ready: Bool { primary?.count == 192 && verifier?.count == 192 }
    }

    public mutating func attach(_ item: Evidence, at index: Int) {
        guard samples.indices.contains(index) else { return }
        var records = evidence ?? [:]
        records[index] = item
        evidence = records
    }

    /// Removing the primary vector promotes the next original, never a learned guess.
    /// Remove only the optional reference that came from that particular sample.
    public mutating func removeSamples(_ indexes: Set<Int>) {
        let kept = samples.indices.filter { !indexes.contains($0) }
        let previous = samples
        guard let first = kept.first, kept.count < previous.count else { return }
        let records = evidence ?? [:]
        evidence = nil
        for (next, old) in kept.enumerated() {
            if let item = records[old] { attach(item, at: next) }
        }
        if let old = referenceSample {
            referenceSample = kept.firstIndex(of: old)
            if referenceSample == nil { referenceMP3 = nil }
        }
        vector = previous[first]
        additionalSamples = kept.count == 1 ? nil : kept.dropFirst().map { previous[$0] }
    }
}
