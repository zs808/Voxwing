import AVFoundation
import FluidAudio
import Foundation

/// Manage one shared engine per model directory. Inference is local, independent
/// between files, and never invokes the framework's automatic download path.
public actor VoiceEngine {
    private let store: ModelStore
    private var installing: Set<VoiceModel> = []
    private var readers: [VoiceModel: Int] = [:]

    public init(directory: URL? = nil) {
        self.init(store: ModelStore(root: directory))
    }

    init(store: ModelStore) {
        // Debug logs can contain transcript text. Suppress them at both sinks.
        AppLogger.minimumLevel = .fault
        AppLogger.mirrorsToConsole = false
        self.store = store
    }

    public func isInstalled(_ model: VoiceModel) -> Bool {
        store.isInstalled(model, model.manifest)
    }

    /// The only network entry point. Call in response to an explicit install action.
    /// Progress runs off the main actor and reaches one after verified files are in place.
    public func install(
        _ model: VoiceModel, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        guard readers[model, default: 0] == 0, installing.insert(model).inserted else {
            throw VoiceError.busy(model)
        }
        defer { installing.remove(model) }
        try await store.install(model, model.manifest, progress: progress)
    }

    public func remove(_ model: VoiceModel) throws {
        guard !installing.contains(model), readers[model, default: 0] == 0 else { throw VoiceError.busy(model) }
        try store.remove(model)
    }

    /// Number voices independently for each file. No previous session is used
    /// for identification unless the caller passes its enrolled profiles.
    public func diarize(_ file: URL, profiles: [VoiceProfile] = [], speakerLimit: Int? = nil) async throws -> VoiceAnalysis {
        let directory = try beginReading(.speakers)
        defer { readers[.speakers, default: 0] -= 1 }
        let duration = try duration(of: file)
        do {
            // Sparse clustering on very short clips can collapse both sides of
            // a conversation. Sample every 0.5 s there, retaining the library's
            // 2 s stride and bounded work per minute for long recordings.
            var config = OfflineDiarizerConfig.default
            if let speakerLimit, speakerLimit > 0 { config = config.withSpeakers(max: speakerLimit) }
            if duration < 90 { config.segmentationStepRatio = 0.05 }
            config.exposeChunkEmbeddings = true
            let manager = OfflineDiarizerManager(config: config)
            manager.initialize(models: try LocalDiarizer.load(directory))
            try Task.checkCancellation()
            let result = try await manager.process(file)
            try Task.checkCancellation()
            return VoiceAnalysis(result: result, duration: duration, profiles: profiles)
        } catch OfflineDiarizationError.noSpeechDetected {
            try Task.checkCancellation()
            return VoiceAnalysis(speakers: [], turns: [])
        }
    }

    /// Local multilingual Parakeet transcription, at word resolution when timestamps exist.
    public func transcribe(_ file: URL) async throws -> [VoiceText] {
        let directory = try beginReading(.parakeet)
        defer { readers[.parakeet, default: 0] -= 1 }
        let duration = try duration(of: file)
        guard duration >= ASRConstants.minimumAudioDurationSeconds else { return [] }
        let models = try AsrModels.loadLocal(from: directory, version: .v3, encoderPrecision: .int8V2)
        try Task.checkCancellation()
        let manager = AsrManager(models: models)
        var state = try TdtDecoderState(decoderLayers: models.version.decoderLayers)
        let result = try await manager.transcribe(file, decoderState: &state)
        try Task.checkCancellation()
        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            return result.text.isEmpty ? [] : [VoiceText(start: 0, end: duration, text: result.text)]
        }
        return words.map { word in
            let start = min(duration, max(0, word.startTime))
            let end = min(duration, max(start, word.endTime))
            return VoiceText(start: start, end: end, text: word.word)
        }
    }

    private func beginReading(_ model: VoiceModel) throws -> URL {
        try Task.checkCancellation()
        guard !installing.contains(model) else { throw VoiceError.busy(model) }
        let directory = try store.verifiedDirectory(model, model.manifest)
        readers[model, default: 0] += 1
        return directory
    }

    private func duration(of url: URL) throws -> Double {
        guard url.isFileURL, let audio = try? AVAudioFile(forReading: url), audio.length > 0 else {
            throw VoiceError.invalidAudio
        }
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        guard duration.isFinite, duration > 0 else { throw VoiceError.invalidAudio }
        return duration
    }
}
