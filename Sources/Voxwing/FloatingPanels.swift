import AppKit
import FinchEngine
import SwiftUI

@MainActor
final class FloatingPanels {
    private var prompt: NSPanel?
    private var controls: NSPanel?
    private var expiry: Task<Void, Never>?
    private(set) var detectedID: String?
    var hasPrompt: Bool { prompt != nil }

    private func makePanel<Content: View>(_ root: Content, top: Bool) -> NSPanel {
        let view = NSHostingView(rootView: root)
        let size = view.fittingSize
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 900)
        let origin = NSPoint(x: top ? area.maxX - size.width - 18 : area.midX - size.width / 2,
                             y: top ? area.maxY - size.height - 16 : area.minY + 28)
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = view
        panel.orderFrontRegardless()
        return panel
    }

    func showControls(_ owner: Workspace, live: LiveSession) {
        hideControls()
        controls = makePanel(LivePill(owner: owner, live: live), top: false)
    }

    func hideControls() { controls?.close(); controls = nil }

    func offer(_ owner: Workspace, app: AudioApplication?, meeting: CalendarMeeting?) {
        guard app != nil || !hasPrompt else { return }
        dismissPrompt()
        detectedID = app?.id
        let canAutoStart = app?.isCallApp == true && owner.preferences.autoStart
            && AudioPermissions.microphone == .authorized
        let delay = canAutoStart ? owner.preferences.autoDelay : 30
        let end = Date.now.addingTimeInterval(Double(delay))
        let card = DetectionCard(owner: owner, app: app, meeting: meeting, deadline: canAutoStart ? end : nil)
        prompt = makePanel(card, top: true)
        expiry = Task { [weak owner, weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let owner, let self else { return }
            guard let app, canAutoStart else { self.dismissPrompt(); return }
            let snapshot = await Task.detached(priority: .userInitiated) { try? AudioDiscovery.applications() }.value
            guard !Task.isCancelled, self.detectedID == app.id else { return }
            self.dismissPrompt()
            guard owner.session == nil, !owner.screenLocked, AudioPermissions.microphone == .authorized,
                  owner.preferences.finishedSetup, owner.preferences.detectMeetings, owner.preferences.autoStart,
                  owner.sheet == nil, let snapshot, let active = CallDetector.activeCall(app, among: snapshot)
            else { return }
            owner.startRecording(target: .application(active), microphone: true, title: "", event: meeting,
                                 localOnly: false, followCall: true)
        }
    }

    func dismissPrompt() {
        expiry?.cancel()
        expiry = nil
        prompt?.close()
        prompt = nil
        detectedID = nil
    }

    func closeAll() { dismissPrompt(); hideControls() }
}

struct DetectionCard: View {
    let owner: Workspace
    let app: AudioApplication?
    let meeting: CalendarMeeting?
    let deadline: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting?.title ?? String(localized: "Call detected")).lineLimit(1).font(.headline)
                    if let deadline {
                        HStack(spacing: 3) {
                            Text(String(localized: "Recording starts in"))
                            Text(deadline, style: .timer).monospacedDigit()
                        }.font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(app.map { String(format: String(localized: "%@ is using your microphone"), "\($0.name)") } ?? String(localized: "Starts in less than a minute"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
            }
            Text(String(localized: "Make sure everyone agrees to recording.")).font(.callout)
            HStack {
                Button(deadline == nil ? String(localized: "Dismiss") : String(localized: "Cancel")) {
                    if let app { owner.detector.dismiss(app.bundleID) }
                    owner.panels.dismissPrompt()
                }.buttonStyle(.glass)
                Spacer()
                if let url = meeting?.joinURL, app == nil {
                    Button(String(localized: "Join")) { NSWorkspace.shared.open(url); owner.panels.dismissPrompt() }.buttonStyle(.glass)
                }
                Button(String(localized: "Set up recording")) { owner.setupRecording(app: app, event: meeting) }
                    .buttonStyle(.glassProminent)
            }
        }
        .padding(18).frame(width: 348)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}

struct LivePill: View {
    let owner: Workspace
    let live: LiveSession
    var body: some View {
        HStack(spacing: 12) {
            Button {
                owner.show(live.id, tab: .transcript)
                owner.activate()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: live.phase == .paused ? "pause.fill" : "waveform")
                        .foregroundStyle(live.phase == .paused ? Color.orange : .red)
                    Text(ClockText.time(live.elapsed)).font(.body.monospacedDigit().weight(.medium))
                }
            }.help(String(localized: "Show transcript"))
            if let plan = live.plan, live.delivering {
                Button(String(localized: "Stop provider requests"), systemImage: plan.options.writer.isLocal ? "desktopcomputer" : "cloud.fill") {
                    owner.stopDelivery(live)
                }.foregroundStyle(.blue).help(String(localized: "Stop requests to ") + plan.options.writer.title + String(localized: " and keep recording locally"))
            }
            if live.microphone {
                Button(live.micMuted ? String(localized: "Unmute recording") : String(localized: "Mute recording"), systemImage: live.micMuted ? "mic.slash.fill" : "mic.fill",
                       action: owner.muteRecording).foregroundStyle(live.micMuted ? Color.orange : .primary)
            }
            Button(String(localized: "Bookmark 30 seconds back"), systemImage: "bookmark", action: owner.bookmarkRecent)
            Button(live.phase == .paused ? String(localized: "Resume") : String(localized: "Pause"), systemImage: live.phase == .paused ? "play.fill" : "pause.fill",
                   action: owner.pauseRecording)
            Button(String(localized: "Stop"), systemImage: "stop.circle.fill") { owner.stopRecording() }.foregroundStyle(.red).font(.title2)
            Button(String(localized: "Hide controls"), systemImage: "xmark", action: owner.panels.hideControls).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 17).padding(.vertical, 11)
        .glassEffect(.regular, in: .capsule)
    }
}
