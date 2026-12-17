import FinchEngine
import SwiftUI

struct CaptureControls: View {
    let app: Workspace
    let live: LiveSession
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 8) {
            controls
            if let plan = live.plan, live.delivering {
                HStack {
                    let writer = plan.options.writer
                    let status = plan.mode == .live ? String(localized: "Live captions") : plan.mode == .after ? String(localized: "Audio after recording") : String(localized: "Transcript after recording")
                    Label(status + " · " + writer.title, systemImage: writer.isLocal ? "desktopcomputer" : "cloud.fill")
                    Spacer()
                    Button(String(localized: "Stop provider requests")) { app.stopDelivery(live) }
                        .buttonStyle(.link).help(String(localized: "Keep recording locally. Anything already sent can’t be recalled."))
                }.font(.callout)
            }
        }.padding(12).background(.red.opacity(0.055), in: .rect(cornerRadius: 15))
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Circle().fill(live.phase == .paused ? .orange : .red).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(live.status).font(.caption).foregroundStyle(.secondary)
                Text(live.clockText).font(.body.monospacedDigit().weight(.medium))
            }
            CaptureMeters(live: live)
            Spacer()
            Group {
                if live.microphone {
                    SmallAction(title: live.micMuted ? String(localized: "Unmute microphone") : String(localized: "Mute this recording’s microphone"),
                                symbol: live.micMuted ? "mic.slash.fill" : "mic.fill",
                                tint: live.micMuted ? .orange : .primary, perform: app.muteRecording)
                }
                SmallAction(title: String(localized: "Bookmark last 30 seconds"), symbol: "bookmark", tint: .primary, perform: app.bookmarkRecent)
                SmallAction(title: live.phase == .paused ? String(localized: "Resume") : String(localized: "Pause"),
                            symbol: live.phase == .paused ? "play.fill" : "pause.fill", tint: .primary, perform: app.pauseRecording)
            }.disabled(!live.canControl)
            Button { app.stopRecording() } label: {
                Label(String(localized: "Stop"), systemImage: "stop.fill")
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
            }.buttonStyle(.glassProminent).tint(.red).disabled(live.phase == .stopping)
        }
    }
}

private struct CaptureMeters: View {
    let live: LiveSession

    var body: some View {
        VStack(spacing: 3) {
            if live.microphone { meter(String(localized: "Mic"), level: live.micLevel, color: .blue) }
            if !live.room { meter(String(localized: "Call"), level: live.callLevel, color: .teal) }
        }
    }

    private func meter(_ name: String, level: Float, color: Color) -> some View {
        HStack {
            Text(name).font(.caption2).foregroundStyle(.secondary).fixedSize().frame(minWidth: 34)
            ProgressView(value: Double(min(max(level * 4, 0), 1))).progressViewStyle(.linear)
                .tint(color).frame(maxWidth: 105).accessibilityLabel(name + String(localized: " input"))
        }
    }
}

struct PlaybackBar: View {
    let app: Workspace
    let note: Meeting
    @Bindable var player: Playback
    @Environment(\.colorScheme) private var colorScheme
    @State private var scrubbing: Double?
    @State private var resume = false

    var body: some View {
        let ink: Color = colorScheme == .dark ? .white : .black
        HStack(spacing: 9) {
            Button {
                if player.playing { player.pause() } else { app.play(note) }
            } label: {
                Label(player.playing ? String(localized: "Pause") : String(localized: "Play"),
                      systemImage: player.playing ? "pause.fill" : "play.fill")
                    .foregroundStyle(ink)
            }.labelStyle(.iconOnly).buttonStyle(.glassProminent).buttonBorderShape(.circle).help(String(localized: "Play or pause"))
            SmallAction(title: String(localized: "Back 10 seconds"), symbol: "gobackward.10", tint: ink) { seek(player.time - 10) }
            Text(ClockText.time(scrubbing ?? player.time)).font(.callout.monospacedDigit()).foregroundStyle(ink)
            Slider(value: Binding(get: { min(max(0, scrubbing ?? player.time), duration) }, set: { scrubbing = $0 }),
                   in: 0...duration) { editing in
                if editing {
                    resume = player.playing
                    player.pause()
                } else if let value = scrubbing {
                    seek(value)
                    scrubbing = nil
                    if resume { app.play(note, from: value) }
                }
            }.accessibilityLabel(String(localized: "Playhead"))
                .overlay {
                    if let edit = note.recordingEdit {
                        GeometryReader { size in
                            ForEach(edit.pieces.indices, id: \.self) { i in
                                let piece = edit.pieces[i]
                                if piece.start > 0 && (piece.offset == 0 || piece.gap > 0) {
                                    Capsule().fill(.orange).frame(width: 3, height: 14)
                                        .position(x: 7 + max(0, size.size.width - 14) * piece.start / duration,
                                                  y: size.size.height / 2)
                                }
                            }
                        }.allowsHitTesting(false)
                    }
                }
            Text(ClockText.time(duration)).font(.callout.monospacedDigit()).foregroundStyle(ink.opacity(0.7))
            SmallAction(title: String(localized: "Forward 10 seconds"), symbol: "goforward.10", tint: ink) { seek(player.time + 10) }
            Menu {
                if let reports = note.audioQuality, !reports.isEmpty {
                    if reports.values.contains(where: \.enhanced) {
                        Picker(String(localized: "Playback source"), selection: Binding(get: {
                            player.meetingID == note.id ? player.enhanced : app.preferences.workflow.playbackEnhanced
                        }, set: { enhanced in
                            guard let vault = app.vault else { return }
                            do { try player.load(note, from: vault, preferEnhanced: enhanced, switchSource: true) }
                            catch { app.report(error) }
                        })) {
                            Text(String(localized: "Original audio")).tag(false)
                            Text(String(localized: "Enhanced audio")).tag(true)
                        }
                    }
                    ForEach(note.tracks, id: \.self) { track in
                        if let report = reports[track.rawValue] {
                            let name = NSLocalizedString(track.rawValue, comment: "")
                            let level = report.range.formatted(.number.precision(.fractionLength(1)))
                            Text(String(format: String(localized: "%@ · %@ LU · %@ quiet speech"), name, level,
                                        report.quietFraction.formatted(.percent.precision(.fractionLength(0)))))
                        }
                    }
                    Divider()
                }
                Picker(String(localized: "Speed"), selection: $player.rate) {
                    ForEach([Float(0.65), 0.8, 1, 1.25, 1.5, 1.75, 2], id: \.self) { value in
                        Text(value.formatted() + "×").tag(value)
                    }
                }
                if note.tracks.count > 1 {
                    Divider()
                    ForEach(note.tracks, id: \.self) { track in
                        Toggle(track == .microphone ? String(localized: "Microphone") : String(localized: "Call audio"), isOn: Binding(get: {
                            !player.muted.contains(track)
                        }, set: { enabled in
                            if enabled { player.muted.remove(track) } else { player.muted.insert(track) }
                        }))
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    if note.audioQuality?.values.contains(where: \.enhanced) == true {
                        Image(systemName: "waveform.badge.magnifyingglass")
                    }
                    Text(player.rate.formatted() + "×").monospacedDigit()
                }
            }.fixedSize().help(String(localized: "Audio source, speed and tracks"))
            if note.duration > 0.2 {
                SmallAction(title: String(localized: "Split recording"), symbol: "scissors", tint: ink.opacity(0.8)) {
                    let point = player.meetingID == note.id && player.time > 0 ? player.time : nil
                    player.pause()
                    app.sheet = .splitRecording(note.id, point)
                }.disabled(app.busy[note.id] != nil)
            }
            SmallAction(title: String(localized: "Bookmark playhead"), symbol: "bookmark", tint: ink.opacity(0.75)) {
                app.addBookmark(note.id, at: player.time)
            }
        }.padding(.horizontal, 14).padding(.vertical, 9)
        .glassEffect(.regular, in: .capsule)
        .onChange(of: note.id) { _, _ in
            scrubbing = nil
            resume = false
        }
    }

    private var duration: Double { max(player.meetingID == note.id ? player.duration : note.duration, 0.01) }

    private func seek(_ time: Double) {
        guard let vault = app.vault else { return }
        do {
            try player.load(note, from: vault, preferEnhanced: app.preferences.workflow.playbackEnhanced)
            player.seek(time)
        } catch { app.report(error) }
    }
}
