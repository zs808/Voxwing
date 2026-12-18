import AVFoundation
import Foundation

struct RecorderEnvironment: Sendable {
    var makeDevice: @Sendable (AudioSource, AudioTarget) throws -> any CaptureDevice = {
        try CoreAudioDevice(source: $0, target: $1)
    }
    var requestMicrophone: @Sendable () async -> Bool = { await AudioPermissions.requestMicrophone() }
    var now: @Sendable () -> UInt64 = { mach_absolute_time() }
    var availableSpace: @Sendable (URL) throws -> Int64 = { folder in
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? .max)
    }
    var pollInterval: Duration = .milliseconds(20)

    func checkSpace(in folder: URL) throws {
        guard try availableSpace(folder) >= 100_000_000 else { throw RecordingError.lowDisk }
    }
}

/// One recording per instance. Consume events through the end of the stream, including
/// final speech segments emitted while stop() is draining the analyzers.
public actor MeetingRecorder {
    public nonisolated let events: AsyncStream<RecordingEvent>
    private let publisher: RecordingEvents
    private let environment: RecorderEnvironment
    private var used = false
    private var recording: ActiveRecording?
    private var ticker: Task<Void, Never>?
    private var completion: Task<RecordingResult, Never>?

    public init() {
        self.init(environment: RecorderEnvironment())
    }

    init(environment: RecorderEnvironment) {
        self.environment = environment
        let events = RecordingEvents()
        publisher = events
        self.events = events.stream
    }

    public func start(folder: URL, target: AudioTarget, microphone: Bool = true,
                      speech: SpeechSettings? = nil, clipSeconds: [AudioSource: Double] = [:],
                      clips: (@Sendable (RecordedClip) -> Void)? = nil) async throws {
        guard !used else { throw RecordingError.alreadyUsed }
        used = true
        do {
            try Task.checkCancellation()
            guard target != .none || microphone else { throw RecordingError.noSource }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try environment.checkSpace(in: folder)
            if microphone, !(await environment.requestMicrophone()) { throw RecordingError.microphoneDenied }
            try Task.checkCancellation()
            // A stop while the privacy prompt was open cancels the pending start.
            guard completion == nil else { throw CancellationError() }
            recording = try ActiveRecording(folder: folder, target: target, microphone: microphone,
                                              speech: speech, clipSeconds: clipSeconds, clips: clips, events: publisher, environment: environment)
            let interval = environment.pollInterval
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { break }
                    guard let self else { break }
                    await self.tick()
                }
            }
        } catch {
            publisher.continuation.finish()
            throw error
        }
    }

    public func setPaused(_ paused: Bool) async {
        do { try recording?.setPaused(paused) }
        catch { await interrupt(error) }
    }

    public func setMicrophoneMuted(_ muted: Bool) async {
        do { try recording?.setMicrophoneMuted(muted) }
        catch { await interrupt(error) }
    }

    func tick() async {
        do { try recording?.tick() }
        catch { await interrupt(error) }
    }

    private func interrupt(_ error: any Error) async {
        publisher.emit(.failed(error.localizedDescription))
        _ = await stop()
    }

    public func stop() async -> RecordingResult {
        if let completion { return await completion.value }
        used = true
        ticker?.cancel()
        ticker = nil
        let output = recording?.finish() ?? RecordedTracks()
        recording = nil
        let task = Task { [publisher] in
            await withTaskGroup(of: Void.self) { group in
                for analyzer in output.analyzers {
                    group.addTask { await analyzer.finish() }
                }
            }
            publisher.continuation.finish()
            return RecordingResult(files: output.files, duration: output.duration, warnings: publisher.warnings)
        }
        completion = task
        return await task.value
    }

    deinit {
        ticker?.cancel()
        publisher.continuation.finish()
    }
}
