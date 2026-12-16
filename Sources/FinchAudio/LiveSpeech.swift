import AVFoundation
import Speech

/// Keep recognition off the recorder's critical path. A slow or unavailable model
/// must not stall recording or retain an unbounded copy of a meeting in memory.
final class LiveSpeech: Sendable {
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let finished: AsyncStream<Void>
    private let worker: Task<Void, Never>
    private let events: RecordingEvents
    private let source: AudioSource

    init(source: AudioSource, settings: SpeechSettings, events: RecordingEvents) {
        self.source = source
        self.events = events
        // 300 blocks of 100 ms each provides 30 seconds for the model to warm up.
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(300))
        let (finished, signal) = AsyncStream<Void>.makeStream()
        self.input = input
        self.finished = finished
        worker = Task {
            defer {
                input.finish()
                signal.finish()
            }
            do {
                _ = try await LocalSpeech.analyze(source: source, settings: settings, live: true) { segment in
                    events.emit(.transcript(segment))
                } input: { analyzer in
                    _ = try await analyzer.analyzeSequence(stream)
                }
            } catch is CancellationError {
                return
            } catch {
                events.emit(.warning(String(format: String(localized: "Live transcription stopped. %@ You can transcribe the saved audio later."), "\(error.localizedDescription)")))
            }
        }
    }

    func submit(_ block: AVAudioPCMBuffer, frame: Int64) {
        let time = CMTime(value: frame, timescale: CMTimeScale(TrackWriter.rate))
        if case .dropped = input.yield(AnalyzerInput(buffer: block, bufferStartTime: time)) {
            input.finish()
            events.emit(.warning(String(format: String(localized: "Live transcription fell behind on the %@ track. Transcribe the saved audio to recover the remaining speech."), "\(source.rawValue)")))
        }
    }

    func finish() async {
        input.finish()
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask { [finished] in
                for await _ in finished {}
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return !Task.isCancelled
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        if timedOut {
            worker.cancel()
            events.emit(.warning(String(format: String(localized: "Live transcription timed out on the %@ track. Transcribe the saved audio to recover the final words."), "\(source.rawValue)")))
        }
    }

    deinit {
        input.finish()
        worker.cancel()
    }
}
