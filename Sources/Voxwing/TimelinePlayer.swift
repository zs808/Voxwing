import AVFoundation
import FinchEngine

/// Schedule file ranges on a shared sample clock, including silent gaps. No temporary mix for playback.
@MainActor
final class TimelinePlayer {
    private let engine = AVAudioEngine()
    private let pitch = AVAudioUnitTimePitch()
    private let mixer = AVAudioMixerNode()
    private var nodes: [AudioTrack: AVAudioPlayerNode] = [:]
    private var files: [(RecordingEdit.Piece, AudioTrack, AVAudioFile)] = []
    private var origin = 0.0
    let duration: Double

    init(_ note: Meeting, vault: NotebookVault, enhanced: Bool) throws {
        guard let edit = note.recordingEdit,
              let format = AVAudioFormat(standardFormatWithSampleRate: AudioFiles.rate, channels: 1)
        else { throw AudioFiles.Failure.format }
        duration = note.duration
        engine.attach(pitch)
        engine.attach(mixer)
        engine.connect(mixer, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        for track in note.tracks {
            let node = AVAudioPlayerNode()
            nodes[track] = node
            engine.attach(node)
            engine.connect(node, to: mixer, format: format)
            for piece in edit.pieces where piece.tracks.contains(track) {
                let file = try AVAudioFile(forReading: vault.audio(track, for: piece.source, enhanced: enhanced))
                guard file.processingFormat.sampleRate == AudioFiles.rate, file.processingFormat.channelCount == 1
                else { throw AudioFiles.Failure.format }
                files.append((piece, track, file))
            }
        }
    }

    func update(rate: Float, muted: Set<AudioTrack>) {
        pitch.rate = rate
        for (track, node) in nodes { node.volume = muted.contains(track) ? 0 : 1 }
    }

    func start(at time: Double, until end: Double) throws {
        origin = time
        for (piece, track, file) in files where piece.end > time && piece.start < end {
            let first = max(piece.start, time)
            let offset = Int64(((piece.offset + first - piece.start) * AudioFiles.rate).rounded())
            let length = min(file.length - offset, Int64(((min(piece.end, end) - first) * AudioFiles.rate).rounded()))
            guard length > 0, length <= Int64(UInt32.max) else { continue }
            let at = AVAudioTime(sampleTime: Int64(((first - time) * AudioFiles.rate).rounded()), atRate: AudioFiles.rate)
            nodes[track]?.scheduleSegment(file, startingFrame: offset, frameCount: UInt32(length), at: at)
        }
        try engine.start()
        let start = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.06))
        for node in nodes.values { node.play(at: start) }
    }

    var position: Double {
        guard let node = nodes.values.first, let time = node.lastRenderTime,
              let clock = node.playerTime(forNodeTime: time) else { return origin }
        return origin + max(0, Double(clock.sampleTime) / clock.sampleRate)
    }

    func pause() {
        for node in nodes.values { node.stop() }
        engine.pause()
    }
}
