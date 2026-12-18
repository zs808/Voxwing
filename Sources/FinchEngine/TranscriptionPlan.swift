import CryptoKit
import Foundation

/// A zero request size means "as few requests as possible". Manual sizes keep
/// fixed boundaries unless the selected transport or model requires less.
struct TranscriptionPlan: Sendable {
    let maximum: Double
    let automatic: Bool
    let conversationBudget: Double
    let key: String

    init(config: ModelConfiguration, kbps: Int?, requested: Double, references: Int) {
        automatic = requested == 0
        let speech = config.speech
        let model = (speech?.model ?? config.model).trimmingCharacters(in: .whitespacesAndNewlines)
        let compressed = config.usesInlineAudio ? kbps : nil
        let bytesPerSecond = compressed.map { Double($0) * 125 } ?? (AudioFiles.rate * 2)
        // Leave space for WAV headers or the MP3 encoder's framing and tags.
        var ceiling = floor(Double(config.audioByteLimit - 4_096) / bytesPerSecond)
        var budget = Double.infinity
        if speech == nil {
            // https://developers.openai.com/api/docs/guides/audio-understanding
            // Single recording duration and cumulative decoded audio are separate
            // limits. Reserve 48 kB/s (24 kHz mono PCM) for the latter as an estimate.
            let name = model.split(separator: "/").last.map(String.init) ?? model
            let astra = ModelConfiguration.isAstra(name)
            if config.provider == .openAI || astra { ceiling = min(ceiling, 1_200) }
            if config.usesInlineAudio || astra {
                budget = floor(64 * 1_024 * 1_024 / 48_000.0) - Double(references * 6)
            }
            if let seconds = config.maxAudioSeconds, seconds > 0 { ceiling = min(ceiling, Double(seconds)) }
            // Estimate 10 audio and 20 structured transcript tokens/s. Keep
            // prompt space, and don't use the recap model's budget for a separate ASR model.
            if let window = config.contextWindow, window > 0 {
                let available = Double(window) * 0.9 - 512 - Double(references * 60)
                budget = min(budget, max(1, floor(available / 30)))
            }
            if automatic {
                ceiling = min(ceiling, budget)
                if let output = config.maxOutputTokens, output > 0 {
                    ceiling = min(ceiling, max(1, floor(Double(output) * 0.9 / 20)))
                }
            }
        }
        conversationBudget = budget
        maximum = max(1, automatic ? ceiling : min(ceiling, requested.isFinite ? max(1, requested) : 30))
        let identity = [config.provider.rawValue, config.api.rawValue, config.baseURL, config.codexPath,
                        speech?.output.rawValue ?? "model", model, String(compressed ?? 0), String(references),
                        String(config.contextWindow ?? 0), String(config.maxOutputTokens ?? 0),
                        String(config.maxAudioSeconds ?? 0)]
        key = SHA256.hash(data: Data(identity.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func window(learned: Double?) -> Double {
        automatic ? min(maximum, max(1, learned ?? maximum)) : maximum
    }

    func ranges(duration: Double, learned: Double? = nil) -> [Range<Double>] {
        guard duration.isFinite, duration > 0, duration <= 86_400 * 365 else { return [] }
        let size = window(learned: learned)
        let count = Int(ceil(duration / size))
        let step = automatic ? duration / Double(count) : size
        var start = 0.0
        return (1...count).map { i in
            let end = i == count ? duration : Self.frame(Double(i) * step)
            defer { start = end }
            return start..<end
        }
    }

    static func frame(_ seconds: Double) -> Double {
        (seconds * AudioFiles.rate).rounded() / AudioFiles.rate
    }
}

/// Store a successful fallback size only after a confirmed size rejection.
/// No audio, credentials, addresses, or meeting identifiers are persisted.
actor TranscriptionLimits {
    static let shared = TranscriptionLimits(persist: true)
    private let persist: Bool
    private var values: [String: [Double]]
    private static let preference = "Voxwing.transcriptionLimits.v1"

    init(persist: Bool = false) {
        self.persist = persist
        values = persist ? UserDefaults.standard.dictionary(forKey: Self.preference) as? [String: [Double]] ?? [:] : [:]
    }

    func maximum(_ key: String, now: Double = Date().timeIntervalSince1970) -> Double? {
        guard let entry = values[key], entry.count == 2, entry[1] > now else { return nil }
        return entry[0]
    }

    func verified(_ key: String, seconds: Double, now: Double = Date().timeIntervalSince1970) {
        let value = max(1, ceil(seconds * AudioFiles.rate) / AudioFiles.rate)
        if let existing = maximum(key, now: now), existing <= value { return }
        values = values.filter { $0.value.count == 2 && $0.value[1] > now }
        values[key] = [value, now + 7 * 86_400]
        if persist { UserDefaults.standard.set(values, forKey: Self.preference) }
    }
}
