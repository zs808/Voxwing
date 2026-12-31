import AppKit
import FinchEngine
import Foundation

extension Workspace {
    func configureServices() {
        configureShortcuts()
        configureAgents()
        configureWatcher()
        refreshEvents()
    }

    func preferencesChanged(_ before: Preferences) {
        if before.matchVoices && !preferences.matchVoices { revokeVoiceRequests() }
        guard hasBooted else { return }
        if before.shortcuts != preferences.shortcuts { configureShortcuts() }
        if before.agentAccess != preferences.agentAccess { configureAgents() }
        if before.calendar != preferences.calendar { refreshEvents() }
        if before.locale != preferences.locale {
            speechStatus = nil
            Task { await refreshModels() }
        }
        if before.floatingControls != preferences.floatingControls {
            if let session, preferences.floatingControls { panels.showControls(self, live: session) }
            else { panels.hideControls() }
        }
        if before.detectMeetings != preferences.detectMeetings || before.includeUnknown != preferences.includeUnknown ||
            before.automaticApps != preferences.automaticApps ||
            before.ignoreApps != preferences.ignoreApps || before.autoStart != preferences.autoStart ||
            before.autoDelay != preferences.autoDelay || before.calendarReminder != preferences.calendarReminder {
            panels.dismissPrompt()
            detector.includeUnknownApps = preferences.includeUnknown
            detector.setAdditionalApps(preferences.automaticApps)
        }
    }

    func sharesWithAgents(_ note: Meeting) -> Bool {
        preferences.agentAccess && !note.localOnly && note.state == .ready && (shareAllMeetings || note.shareWithAgents)
    }

    func agentMeetings() -> [Meeting] {
        guard preferences.agentAccess, failedRevocations.isEmpty, !screenLocked, !demo else { return [] }
        return meetings.compactMap { note in
            guard sharesWithAgents(note) else { return nil }
            // The bridge rechecks agentReadable before and after each query.
            var visible = note
            visible.shareWithAgents = true
            return visible
        }
    }

    func configureAgents() {
        if preferences.agentAccess && failedRevocations.isEmpty && !demo {
            do {
                try server.start { [weak self] in
                    self?.agentMeetings() ?? []
                }
            } catch { report(error) }
        } else { server.stop() }
        agentStatus = server.isRunning
    }

    func configureShortcuts() {
        shortcutStatus = nil
        guard preferences.shortcuts && !demo else { shortcuts.stop(); return }
        shortcutStatus = shortcuts.start { [weak self] id in
            guard let self, !self.screenLocked else { return }
            switch id {
            case 0: self.activate()
            case 1:
                if self.session != nil { self.stopRecording() } else { self.setupRecording() }
            case 2: self.pauseRecording()
            case 3: self.bookmarkRecent()
            case 4: self.muteRecording()
            default: break
            }
        }
    }

    func refreshEvents() {
        events = preferences.calendar && calendar.authorized && !demo ? calendar.upcoming() : []
    }

    func configureWatcher() {
        detector = CallDetector(additionalApps: preferences.automaticApps, includeUnknownApps: preferences.includeUnknown)
        detectionTask?.cancel()
        detectionTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                if let self, !self.screenLocked {
                    if tick % 60 == 0 { self.refreshEvents() }
                    if tick % 3600 == 0 { self.applyRetention() }
                    if self.preferences.detectMeetings && self.preferences.finishedSetup
                        || self.sheet?.id == Presentation.capture.id
                        || self.session?.app != nil && (self.preferences.participantHints || self.session?.followsCall == true) {
                        await self.sampleActivity()
                    }
                    if self.preferences.calendarReminder && self.session == nil && self.preferences.finishedSetup {
                        self.remindIfNeeded()
                    }
                    tick += 1
                } else if let self {
                    await self.checkLockedCallEnd()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func checkLockedCallEnd(now: Date = .now, isActive: @Sendable (AudioApplication) async throws -> Bool = { app in
        try await Task.detached(priority: .utility) {
            CallDetector.activeCall(app, among: try AudioDiscovery.applications()) != nil
        }.value
    }) async {
        guard sessionGate.screenLock, !sessionGate.sleeping, !sessionGate.signedOutOfConsole,
              preferences.stopAfterCall, let live = session, live.canControl,
              live.followsCall, let app = live.app else { return }
        // A failed audio query is not evidence that the call ended.
        guard let active = try? await isActive(app), !Task.isCancelled, session === live, live.canControl,
              sessionGate.screenLock, preferences.stopAfterCall, live.followsCall else { return }
        if detector.followedCallEnded(app, active: active, now: now) {
            stopRecording(analyze: false)
        }
    }

    func sampleActivity() async {
        do {
            let detected = try await Task.detached(priority: .utility) { try AudioDiscovery.applications() }.value
            guard !screenLocked, !Task.isCancelled else { return }
            if applications != detected { applications = detected }
            detectionIssue = nil
            let detecting = preferences.detectMeetings && preferences.finishedSetup
            if let app = session?.app, detecting, session?.followsCall == false,
               let active = CallDetector.activeCall(app, among: detected) {
                session?.followsCall = true
                detector.follow(active)
            }
            if detecting || session?.followsCall == true {
                let canOffer = detecting && sheet == nil && session == nil && !panels.hasPrompt
                for event in detector.update(detected, excluding: preferences.exclusions, canOffer: canOffer) {
                    switch event {
                    case .started(let app):
                        let meeting = events.first { $0.start <= Date.now.addingTimeInterval(180) && $0.end > .now }
                        panels.offer(self, app: app, meeting: meeting)
                    case .ended(let app):
                        if panels.detectedID == app.id { panels.dismissPrompt() }
                        if preferences.stopAfterCall, let live = session, live.app?.id == app.id, live.followsCall {
                            stopRecording()
                        }
                    }
                }
            }
            if let live = session, live.phase == .recording, preferences.participantHints, let app = live.app,
               ParticipantHints.authorized, let name = await ParticipantHints.currentSpeaker(bundleID: app.bundleID),
               live === session, live.phase == .recording, !screenLocked, preferences.participantHints {
                live.cues.append(SpeakerCue(time: live.elapsed, name: name))
            }
        } catch {
            applications = []
            if panels.detectedID != nil { panels.dismissPrompt() }
            detectionIssue = String(localized: "Audio activity is unavailable. You can still start a recording manually.")
        }
    }

    private func remindIfNeeded() {
        guard !panels.hasPrompt, sheet == nil else { return }
        if let next = events.first(where: { event in
            (0...60).contains(event.start.timeIntervalSinceNow) && !reminderIDs.contains(event.id)
        }) {
            reminderIDs.insert(next.id)
            panels.offer(self, app: nil, meeting: next)
        }
    }

    func enableCalendar() {
        guard !demo else { return }
        Task {
            do {
                let allowed = try await calendar.request()
                preferences.calendar = allowed
                if allowed { refreshEvents() }
                else { notice = Notice(message: String(localized: "Allow calendar access in System Settings to see upcoming meetings.")) }
            } catch { report(error) }
        }
    }
}
