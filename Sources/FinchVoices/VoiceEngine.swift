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

    /// A reviewed time range is better evidence than re-clustering the whole
    /// meeting. Read only these parts of the saved track, in memory.
    public func voiceSamples(_ file: URL, ranges: [Range<Double>]) async throws -> [[Float]?] {
        try await voiceSamples(file, groups: ranges.map { [$0] })
    }

    /// A short-turn probe concatenates only the selected speaker's solo
    /// intervals. Gaps, other speakers and padding never count as evidence.
    public func voiceSamples(_ file: URL, groups: [[Range<Double>]]) async throws -> [[Float]?] {
        guard !groups.isEmpty else { return [] }
        let directory = try beginReading(.speakers)
        defer { readers[.speakers, default: 0] -= 1 }
        let input = try AVAudioFile(forReading: file)
        let rate = input.processingFormat.sampleRate
        let converter = AudioConverter()
        var config = OfflineDiarizerConfig.default
        // Each clip already fits one 10s window. Don't count the same voice
        // again in the default overlapping windows every two seconds.
        config.segmentationStepRatio = 1
        config.exposeChunkEmbeddings = true
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: try LocalDiarizer.load(directory))
        var result: [[Float]?] = []
        for group in groups {
            try Task.checkCancellation()
            var audio: [Float] = []
            var end = 0.0
            for range in group {
                let start = range.lowerBound
                let length = min(10 - Double(audio.count) / 16_000, range.upperBound - start, Double(input.length) / rate - start)
                guard start.isFinite, start >= end, length > 0, length * rate >= 1,
                      let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(length * rate))
                else { continue }
                input.framePosition = AVAudioFramePosition(start * rate)
                try input.read(into: buffer)
                audio += try converter.resampleBuffer(buffer).prefix(160_000 - audio.count)
                end = range.upperBound
                if audio.count >= 160_000 { break }
            }
            guard audio.count >= 48_000 else { result.append(nil); continue }
            do {
                let analysis = try await manager.process(audio: audio)
                let candidates = (analysis.chunkEmbeddings ?? []).filter { $0.endTimeSeconds - $0.startTimeSeconds >= 2 }
                // A second substantial voice makes this particular sample ambiguous.
                result.append(candidates.count == 1 ? candidates[0].embedding256 : nil)
            } catch OfflineDiarizationError.noSpeechDetected {
                result.append(nil)
            }
        }
        return result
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
