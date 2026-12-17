import AVFoundation
import FinchEngine
import Observation

@MainActor @Observable
final class Playback {
    private(set) var meetingID: UUID?
    private(set) var playing = false
    private(set) var enhanced = false
    private(set) var time: Double = 0 {
        didSet {
            if time.rounded(.down) != oldValue.rounded(.down) { second = Int(time) }
        }
    }
    private(set) var second = 0
    var rate: Float = 1 { didSet { players.values.forEach { $0.rate = rate } } }
    var muted: Set<AudioTrack> = [] {
        didSet { for (track, player) in players { player.volume = muted.contains(track) ? 0 : 1 } }
    }
    @ObservationIgnored private var players: [AudioTrack: AVAudioPlayer] = [:]
    @ObservationIgnored private var clock: Task<Void, Never>?

    func load(_ meeting: Meeting, from vault: NotebookVault, preferEnhanced: Bool = true,
              switchSource: Bool = false) throws {
        let same = meeting.id == meetingID
        if same && !switchSource { return }
        let useEnhanced = preferEnhanced && meeting.tracks.contains { vault.hasEnhancedAudio($0, for: meeting.id) }
        let position = same ? time : 0
        let resume = same && playing
        var prepared: [AudioTrack: AVAudioPlayer] = [:]
        for track in meeting.tracks {
            let player = try AVAudioPlayer(contentsOf: vault.audio(track, for: meeting.id, enhanced: useEnhanced))
            player.enableRate = true
            player.rate = rate
            player.volume = same && muted.contains(track) ? 0 : 1
            guard player.prepareToPlay() else { throw AudioFiles.Failure.conversion }
            prepared[track] = player
        }
        guard !prepared.isEmpty else { throw AudioFiles.Failure.noTrack }
        if same { pause() } else { close() }
        players = prepared
        meetingID = meeting.id
        enhanced = useEnhanced
        seek(position)
        if resume { play(from: position) }
    }

    var duration: Double { players.values.map(\.duration).max() ?? 0 }

    func play(from newTime: Double? = nil, for seconds: Double? = nil) {
        pause()
        guard let device = players.values.first else { return }
        time = min(max(newTime ?? time, 0), duration)
        if time >= duration { time = 0 }
        let end = seconds.map { min(duration, time + $0) } ?? duration
        let tick = device.deviceCurrentTime + 0.06
        for player in players.values where time < player.duration {
            player.currentTime = time
            _ = player.play(atTime: tick)
        }
        playing = true
        clock = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(95))
            while !Task.isCancelled {
                guard let self else { return }
                if let current = self.players.values.filter(\.isPlaying).map(\.currentTime).max(), current < end {
                    self.time = current
                } else {
                    self.pause()
                    self.time = end
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func seek(_ newTime: Double) {
        time = min(max(0, newTime), duration)
        if playing { play(from: time) }
    }

    func pause() {
        clock?.cancel()
        clock = nil
        players.values.forEach { $0.pause() }
        playing = false
    }

    func close() {
        pause()
        players.removeAll()
        muted.removeAll()
        meetingID = nil
        enhanced = false
        time = 0
    }
}
