import AVFoundation
import Foundation

struct RecordedTracks: Sendable {
    var files: [AudioSource: URL] = [:]
    var duration: Double = 0
    var analyzers: [LiveSpeech] = []
}

private final class RecordingTrack {
    let source: AudioSource
    let device: any CaptureDevice
    let writer: TrackWriter
    var analyzer: LiveSpeech?
    var clips: ClipAccumulator?
    var enabledFrom: UInt64 = 0
    var enabledFrame: Int64 = 0
    var lastPacket: UInt64 = 0

    init(source: AudioSource, target: AudioTarget, folder: URL, environment: RecorderEnvironment) throws {
        self.source = source
        let rate: Double
        do {
            device = try environment.makeDevice(source, target)
            do { rate = try device.start() }
            catch {
                _ = device.stop()
                throw error
            }
        } catch let error as RecordingError { throw error }
        catch { throw RecordingError.unavailable(source, error.localizedDescription) }
        do {
            let url = folder.appendingPathComponent("\(source.rawValue).caf")
            writer = try TrackWriter(url: url, inputRate: rate)
        } catch {
            _ = device.stop()
            throw error
        }
    }

    func enable(at time: UInt64) {
        enabledFrom = time
        enabledFrame = writer.frames
        lastPacket = time
        device.ring.enable(from: time)
    }

    func checkHealth(at now: UInt64, activelyRecording: Bool) throws {
        do { try device.checkHealth() }
        catch let error as RecordingError { throw error }
        catch { throw RecordingError.unavailable(source, error.localizedDescription) }
        if activelyRecording, now > lastPacket, now - lastPacket >= AVAudioTime.hostTime(forSeconds: 5) {
            throw RecordingError.unavailable(source, String(localized: "The device stopped delivering audio."))
        }
    }

    var silenceWarning: String {
        switch source {
        case .microphone:
            String(localized: "The microphone track contains only silence. Check your input device and microphone permission.")
        case .system:
            String(localized: "The system track contains only silence. Check playback and System Settings > Privacy & Security > Screen & System Audio Recording.")
        }
    }

    var sustainedSilenceWarning: String? {
        let lastSignal = max(enabledFrame, writer.lastSignalFrame ?? 0)
        let limit: Int64 = writer.hasSignal ? 30 : 10
        guard writer.frames - lastSignal >= limit * Int64(TrackWriter.rate) else { return nil }
        if !writer.hasSignal { return silenceWarning }
        return String(format: String(localized: "The %@ track has recorded silence for 30 seconds. Check that the source is still playing or connected."), "\(source.rawValue)")
    }
}

/// All methods run on the recorder actor. Each input clock is projected onto the
/// same host-time origin. Closing an active interval removes pauses from both tracks.
final class ActiveRecording {
    private let events: RecordingEvents
    private let environment: RecorderEnvironment
    private let folder: URL
    private var tracks: [AudioSource: RecordingTrack] = [:]
    private var origin: UInt64 = 0
    private var baseFrame: Int64 = 0
    private var paused = false
    private var muted = false
    private var lastHealthCheck: UInt64 = 0
    private var lastMeter: UInt64 = 0
    private var closed = false
    private var recordingActivity: NSObjectProtocol?

    // Allow display sleep and screen locking. Only defer idle system sleep.
    private func setRecordingActivity(_ active: Bool) {
        if active && recordingActivity == nil {
            recordingActivity = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled, reason: "Recording audio")
        } else if !active, let recordingActivity {
            ProcessInfo.processInfo.endActivity(recordingActivity)
            self.recordingActivity = nil
        }
    }

    init(folder: URL, target: AudioTarget, microphone: Bool, speech: SpeechSettings?,
         clipSeconds: [AudioSource: Double] = [:],
         clips: (@Sendable (RecordedClip) -> Void)?,
         events: RecordingEvents, environment: RecorderEnvironment) throws {
        self.folder = folder
        self.events = events
        self.environment = environment
        do {
            // Both inputs remain gated until every requested source has opened.
            try Task.checkCancellation()
            if microphone {
                tracks[.microphone] = try RecordingTrack(source: .microphone, target: target,
                                                        folder: folder, environment: environment)
            }
            if target != .none {
                try Task.checkCancellation()
                tracks[.system] = try RecordingTrack(source: .system, target: target,
                                                     folder: folder, environment: environment)
            }
            try Task.checkCancellation()
            for track in tracks.values {
                let analyzer = speech.map { LiveSpeech(source: track.source, settings: $0, events: events) }
                let collector = clips.map { ClipAccumulator(source: track.source, seconds: clipSeconds[track.source], send: $0) }
                track.analyzer = analyzer
                track.clips = collector
                track.writer.onBlock = { block, frame in
                    analyzer?.submit(block, frame: frame)
                    collector?.append(block, frame: frame)
                }
            }
            origin = environment.now()
            lastHealthCheck = origin
            lastMeter = origin
            try Task.checkCancellation()
        } catch {
            closed = true
            for track in tracks.values {
                _ = track.device.stop()
                try? track.writer.close()
                try? FileManager.default.removeItem(at: track.writer.url)
            }
            throw error
        }
        setRecordingActivity(true)
        for track in tracks.values { track.enable(at: origin) }
    }

    private func frame(at time: UInt64) -> Int64 {
        guard !paused, time >= origin else { return baseFrame }
        let seconds = AVAudioTime.seconds(forHostTime: time - origin)
        return baseFrame + Int64((seconds * Double(TrackWriter.rate)).rounded())
    }

    private func drain(_ track: RecordingTrack, until now: UInt64) throws {
        guard !paused else { return }
        if muted && track.source == .microphone {
            try track.writer.pad(to: frame(at: now))
            return
        }
        let ring = track.device.ring
        if ring.receivedInvalidBuffer {
            throw RecordingError.unavailable(track.source, String(localized: "The hardware sent an unexpected audio format."))
        }
        if ring.didOverflow {
            events.emit(.warning(String(format: String(localized: "A gap in the %@ audio was replaced with silence."), "\(track.source.rawValue)")))
        }
        try ring.drain { samples, time in
            guard time >= track.enabledFrom else { return }
            guard time <= now || time - now <= AVAudioTime.hostTime(forSeconds: 0.1) else {
                throw TrackError.invalidTime
            }
            try track.writer.append(samples, atFrame: frame(at: time))
            track.lastPacket = time
        }
    }

    func setPaused(_ value: Bool) throws {
        guard paused != value else { return }
        setRecordingActivity(!value)
        if value {
            for track in tracks.values { track.device.ring.suspend() }
            let now = environment.now()
            for track in tracks.values { try drain(track, until: now) }
            baseFrame = max(frame(at: now), tracks.values.map { $0.writer.frames }.max() ?? 0)
            paused = true
            for track in tracks.values {
                try track.writer.pad(to: baseFrame)
                track.writer.resetConversion()
            }
            meter(at: now)
        } else {
            origin = environment.now()
            paused = false
            for track in tracks.values where !muted || track.source != .microphone {
                track.enable(at: origin)
            }
        }
    }

    func setMicrophoneMuted(_ value: Bool) throws {
        guard muted != value, let mic = tracks[.microphone] else { return }
        if !paused {
            if value { mic.device.ring.suspend() }
            let now = environment.now()
            try drain(mic, until: now)
            try mic.writer.pad(to: frame(at: now))
            mic.writer.resetConversion()
            if !value { mic.enable(at: now) }
        }
        muted = value
    }

    func tick() throws {
        let now = environment.now()
        for track in tracks.values { try drain(track, until: now) }
        if now >= lastHealthCheck && now - lastHealthCheck >= AVAudioTime.hostTime(forSeconds: 1) {
            try environment.checkSpace(in: folder)
            for track in tracks.values {
                let active = !paused && !(muted && track.source == .microphone)
                try track.checkHealth(at: now, activelyRecording: active)
                if active, let warning = track.sustainedSilenceWarning { events.emit(.warning(warning)) }
            }
            lastHealthCheck = now
        }
        if now >= lastMeter && now - lastMeter >= AVAudioTime.hostTime(forSeconds: 0.1) { meter(at: now) }
    }

    private func meter(at now: UInt64) {
        lastMeter = now
        events.emit(.levels(elapsed: Double(frame(at: now)) / Double(TrackWriter.rate),
                            microphone: tracks[.microphone]?.writer.takePeak() ?? 0,
                            system: tracks[.system]?.writer.takePeak() ?? 0))
    }

    func finish() -> RecordedTracks {
        defer { setRecordingActivity(false) }
        closed = true
        for track in tracks.values { track.device.ring.suspend() }
        let now = environment.now()
        var output = RecordedTracks()
        for track in tracks.values {
            for warning in track.device.stop() { events.emit(.warning(warning)) }
            do { try drain(track, until: now) }
            catch { events.emit(.warning(error.localizedDescription)) }
        }
        let end = max(frame(at: now), tracks.values.map { $0.writer.frames }.max() ?? 0)
        for track in tracks.values {
            let writer = track.writer
            do { try writer.pad(to: end) }
            catch { events.emit(.warning(error.localizedDescription)) }
            do { try writer.close() }
            catch { events.emit(.warning(String(format: String(localized: "Could not finish the %@ file. %@"), "\(track.source.rawValue)", "\(error.localizedDescription)"))) }
            track.clips?.flush()
            if let analyzer = track.analyzer { output.analyzers.append(analyzer) }
            if !writer.hasSignal { events.emit(.warning(track.silenceWarning)) }
            do {
                let file = try AVAudioFile(forReading: writer.url)
                guard file.length > 0 else { throw SpeechFailure.emptyFile }
                output.files[track.source] = writer.url
                output.duration = max(output.duration, Double(file.length) / file.fileFormat.sampleRate)
            } catch {
                events.emit(.warning(String(format: String(localized: "Could not recover the %@ track. %@"), "\(track.source.rawValue)", "\(error.localizedDescription)")))
            }
        }
        return output
    }

    deinit {
        if !closed { _ = finish() }
    }
}
