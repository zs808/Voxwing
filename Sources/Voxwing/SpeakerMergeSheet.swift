import FinchEngine
import SwiftUI

enum SpeakerMergeMethod { case local, astra }

enum SpeakerMergePlan {
    case local
    case astra(NotebookIntelligence)

    var status: String {
        switch self {
        case .local: String(localized: "Aligning speakers on this Mac")
        case .astra: String(localized: "Selecting voice samples")
        }
    }
}

/// Per-operation only. No preference or consent follows the user to the next meeting.
struct SpeakerMergeChoice {
    var method: SpeakerMergeMethod = .local {
        didSet { if method != oldValue { confirmed = false } }
    }
    var writer: Writer = .codex {
        didSet { if writer != oldValue { confirmed = false } }
    }
    var countText = "" {
        didSet { if countText != oldValue { confirmed = false } }
    }
    var speakerLimit: Int? { Int(countText.trimmed) }
    var validCount: Bool { countText.trimmed.isEmpty || (speakerLimit ?? 0) > 0 }
    var confirmed = false

    func allowed(localOnly: Bool, speakersInstalled: Bool) -> Bool {
        guard validCount else { return false }
        return switch method {
        case .local: speakersInstalled
        case .astra: !localOnly && confirmed && (writer == .codex || writer == .openAI)
        }
    }

    func plan(in settings: Preferences, localOnly: Bool, speakersInstalled: Bool) throws -> SpeakerMergePlan {
        guard allowed(localOnly: localOnly, speakersInstalled: speakersInstalled) else { throw IntelligenceFailure.privacy }
        switch method {
        case .local: return .local
        case .astra:
            var options = settings
            options.writer = writer
            guard options.endpoint.acceptsAudio else { throw ModelError.audioUnsupported }
            options.endpoint.speech = nil
            guard let config = try options.configuration() else { throw ModelError.missingModel }
            guard writer != .openAI || config.hasKey else { throw ModelError.invalidKey }
            return .astra(NotebookIntelligence(config: config, uploadKbps: options.uploadKbps))
        }
    }
}
