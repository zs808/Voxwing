import Foundation

/// A previously enrolled voice. The caller owns consent, encryption, and deletion.
/// VoiceEngine never writes embeddings or transcript text to its models directory.
public struct VoiceProfile: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let embedding: [Float]

    public init(id: UUID, embedding: [Float]) {
        self.id = id
        self.embedding = embedding
    }
}

public struct VoiceSpeaker: Identifiable, Equatable, Sendable {
    /// Local to this analysis, numbered from one in order of first speech.
    public let id: Int
    /// Optional enrollment material. Absent for too little solo speech or invalid model output.
    public let embedding: [Float]?
    /// Present only on an unambiguous match against explicitly supplied profiles.
    public let profileID: UUID?
    /// Best cosine similarity, not a probability. A score alone does not establish a match.
    public let similarity: Float?

    public init(id: Int, embedding: [Float]? = nil, profileID: UUID? = nil, similarity: Float? = nil) {
        self.id = id
        self.embedding = embedding
        self.profileID = profileID
        self.similarity = similarity
    }
}

/// Times throughout this module are seconds from the beginning of the audio file.
public struct VoiceTurn: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let speakerID: Int

    public init(start: Double, end: Double, speakerID: Int) {
        self.start = start
        self.end = end
        self.speakerID = speakerID
    }
}

/// One indivisible timed word or phrase.
public struct VoiceText: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct VoiceLine: Equatable, Sendable, Codable {
    public let start: Double
    public let end: Double
    public let text: String
    public let speakerID: Int?
    /// True if multiple distinct speakers were active simultaneously during this interval.
    public let overlap: Bool
    /// Present only when the provider assigned a speaker within this request.
    public let modelClip: Int?

    public init(start: Double, end: Double, text: String, speakerID: Int? = nil, overlap: Bool = false, modelClip: Int? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.speakerID = speakerID
        self.overlap = overlap
        self.modelClip = modelClip
    }
}

public struct VoiceAnalysis: Equatable, Sendable {
    public let speakers: [VoiceSpeaker]
    public let turns: [VoiceTurn]

    public init(speakers: [VoiceSpeaker], turns: [VoiceTurn]) {
        self.speakers = speakers
        self.turns = turns
    }
}
