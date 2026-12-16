import AVFoundation
import Foundation
import Speech

public enum AudioSource: String, Codable, CaseIterable, Sendable {
    case microphone, system
}

public struct SpeechSettings: Equatable, Sendable {
    public let locale: String
    public let hints: [String]

    public init(locale: String = "en-US", hints: [String] = []) {
        self.locale = locale
        var seen = Set<String>()
        self.hints = hints.compactMap {
            let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !value.isEmpty && seen.insert(value).inserted ? value : nil
        }
    }
}

public enum SpeechAssetStatus: Sendable, Equatable {
    case unsupported, available, downloading, installed
}

/// Times are seconds from the first frame of the file, with recording pauses removed.
public struct SpeechSegment: Sendable, Equatable {
    public let source: AudioSource
    public let start: Double
    public let end: Double
    public let text: String
    public let isFinal: Bool

    public init(source: AudioSource, start: Double, end: Double, text: String, isFinal: Bool) {
        self.source = source
        self.start = start
        self.end = end
        self.text = text
        self.isFinal = isFinal
    }
}

enum SpeechFailure: LocalizedError {
    case unsupported(String)
    case missingAsset(String)
    case emptyFile

    var errorDescription: String? {
        switch self {
        case .unsupported(let locale):
            String(format: String(localized: "On-device transcription is unavailable for %@. Choose a supported language."), "\(locale)")
        case .missingAsset(let locale):
            String(format: String(localized: "Download the %@ speech model before transcribing."), "\(locale)")
        case .emptyFile:
            String(localized: "The audio file contains no samples.")
        }
    }
}

public enum LocalSpeech {
    public static func locales() async -> [String] {
        guard SpeechTranscriber.isAvailable else { return [] }
        return await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    public static func status(for settings: SpeechSettings) async -> SpeechAssetStatus {
        guard let module = try? await module(for: settings) else { return .unsupported }
        switch await AssetInventory.status(forModules: [module]) {
        case .installed: return .installed
        case .supported: return .available
        case .downloading: return .downloading
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    /// Only this explicit operation can initiate a speech model download.
    public static func install(_ settings: SpeechSettings) async throws {
        let module = try await module(for: settings)
        if await AssetInventory.status(forModules: [module]) == .installed { return }
        try Task.checkCancellation()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await withTaskCancellationHandler {
                try await request.downloadAndInstall()
            } onCancel: {
                request.progress.cancel()
            }
        }
        try Task.checkCancellation()
        guard await AssetInventory.status(forModules: [module]) == .installed else {
            throw SpeechFailure.missingAsset(settings.locale)
        }
    }

    /// Streams final segments as the file is read. SpeechAnalyzer handles input format conversion.
    public static func transcribe(
        file: URL, source: AudioSource, settings: SpeechSettings,
        onSegment: @escaping @Sendable (SpeechSegment) async -> Void = { _ in }
    ) async throws -> [SpeechSegment] {
        try Task.checkCancellation()
        return try await analyze(source: source, settings: settings, onSegment: onSegment) { analyzer in
            let input = try AVAudioFile(forReading: file)
            guard input.length > 0 else { throw SpeechFailure.emptyFile }
            _ = try await analyzer.analyzeSequence(from: input)
        }
    }

    private static func module(for settings: SpeechSettings) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: settings.locale))
        else { throw SpeechFailure.unsupported(settings.locale) }
        return SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
    }

    static func analyze(
        source: AudioSource, settings: SpeechSettings, live: Bool = false,
        onSegment: @escaping @Sendable (SpeechSegment) async -> Void,
        input: @Sendable (SpeechAnalyzer) async throws -> Void
    ) async throws -> [SpeechSegment] {
        let transcriber = try await module(for: settings)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw SpeechFailure.missingAsset(settings.locale)
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !settings.hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(settings.hints.prefix(100))
            try await analyzer.setContext(context)
        }
        let results = Task {
            var timeline = SpeechTimeline(source: source)
            var finals: [SpeechSegment] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                guard live || result.isFinal,
                      let segment = timeline.accept(
                        String(result.text.characters), start: result.range.start.seconds,
                        end: result.range.end.seconds, isFinal: result.isFinal
                      ) else { continue }
                if !live { finals.append(segment) }
                await onSegment(segment)
            }
            return finals
        }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await input(analyzer)
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                let segments = try await results.value
                // An AsyncSequence can finish normally in response to cancellation.
                // Its partial output must never be published as a completed file job.
                try Task.checkCancellation()
                return segments
            } onCancel: {
                results.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            try Task.checkCancellation()
            throw error
        }
    }
}

struct SpeechTimeline {
    let source: AudioSource
    private(set) var finalizedThrough: Double = 0
    private(set) var provisionalStart: Double?

    mutating func accept(_ text: String, start: Double, end: Double, isFinal: Bool) -> SpeechSegment? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, start.isFinite, end.isFinite, end > max(start, finalizedThrough) else { return nil }
        var onset = max(start, finalizedThrough)
        if let provisionalStart, provisionalStart < end { onset = max(onset, provisionalStart) }
        provisionalStart = isFinal ? nil : onset
        if isFinal { finalizedThrough = end }
        return SpeechSegment(source: source, start: onset, end: end, text: text, isFinal: isFinal)
    }
}
