import AVFoundation
import AppKit
import FinchEngine
import Observation

@MainActor @Observable
final class LiveSession {
    enum Phase { case starting, recording, paused, stopping }
    let id: UUID
    let app: AudioApplication?
    let microphone: Bool
    let room: Bool
    let plan: CapturePlan?
    let settings: Preferences
    let clips: LiveClipQueue?
    var usesLocalCaptions: Bool { settings.liveCaptions && clips == nil && plan?.mode != .after }
    var clipSeconds: [AudioSource: Double] = [:]
    var journal: RequestJournal?
    private(set) var delivering: Bool
    @ObservationIgnored var captionTask: Task<Void, Never>?
    let recorder = MeetingRecorder()
    var phase: Phase = .starting
    var micMuted = false
    // Bookmarks, speaker cues and the final save need the full sample time.
    // Observing that clock in a toolbar would invalidate the window at meter rate.
    @ObservationIgnored private(set) var elapsed: Double = 0
    private(set) var clockText = ClockText.time(0)
    private(set) var micLevel: Float = 0
    private(set) var callLevel: Float = 0
    private(set) var interim: [AudioSource: String] = [:]
    var speakerIDs: [AudioSource: String] = [:]
    var referenceSpeakers: [UUID: String] = [:]
    var nextModelClip = 0
    var unresolved = false
    var cues: [SpeakerCue] = []
    var followsCall = false
    // Following the end of a call is also possible for manual recordings.
    // Only the allowlist countdown sets this identifier.
    var automaticAppID: String?
    private(set) var automaticProcessingCancelled = false
    @ObservationIgnored var startup: Task<Void, Never>?
    @ObservationIgnored var listener: Task<Void, Never>?
    @ObservationIgnored var ending: Task<Void, Never>?

    init(id: UUID, app: AudioApplication?, microphone: Bool, room: Bool,
         plan: CapturePlan? = nil, settings: Preferences = Preferences()) {
        self.id = id
        self.app = app
        self.microphone = microphone
        self.room = room
        self.settings = settings
        self.plan = plan
        self.delivering = plan != nil
        self.clips = plan?.mode == .live
            ? LiveClipQueue(separateMicrophone: microphone && !room) : nil
    }

    func updateLevels(elapsed: Double, microphone: Float, system: Float) {
        if elapsed.rounded(.down) != self.elapsed.rounded(.down) {
            clockText = ClockText.time(elapsed)
        }
        self.elapsed = elapsed
        if micLevel != microphone { micLevel = microphone }
        if callLevel != system { callLevel = system }
    }

    func updateInterim(_ text: String?, for source: AudioSource) {
        guard interim[source] != text else { return }
        interim[source] = text
    }

    func revoke() {
        automaticProcessingCancelled = true
        delivering = false
        captionTask?.cancel()
        clips?.finish()
    }

    func finishCaptions() async throws {
        guard let captionTask else { return }
        try await withTaskCancellationHandler {
            await captionTask.value
            try Task.checkCancellation()
        } onCancel: { captionTask.cancel() }
        self.captionTask = nil
    }

    var canControl: Bool { phase == .recording || phase == .paused }
    var status: String {
        switch phase {
        case .starting: String(localized: "Connecting…")
        case .recording: String(localized: "Recording")
        case .paused: String(localized: "Paused")
        case .stopping: String(localized: "Saving…")
        }
    }
}

extension Workspace {
    func setupRecording(app: AudioApplication? = nil, event: CalendarMeeting? = nil) {
        if let session { show(session.id, tab: .transcript); activate(); return }
        if demo { notify(String(localized: "Recording is disabled in the demo library.")); return }
        pendingCalendar = event ?? events.first { $0.start <= .now && $0.end > .now }
        pendingApp = app ?? applications.first { $0.hasInput && $0.hasOutput && ($0.isCallApp || preferences.automaticApps.contains($0.id.lowercased())) }
        panels.dismissPrompt()
        present(.capture)
    }

    func startRecording(target: AudioTarget, microphone: Bool, title: String, event: CalendarMeeting?,
                        localOnly: Bool, followCall: Bool, choice: CaptureChoice = CaptureChoice(),
                        automatic: Bool = false, continuing parent: UUID? = nil) {
        guard let vault, !demo, session == nil, !screenLocked else { return }
        let plan: CapturePlan?
        let saved = preferences.forWorkflow(preferences.workflow.after)
        do { plan = try choice.plan(in: choice.mode == .live ? preferences : saved,
                                    localOnly: localOnly, contacts: knownVoices) }
        catch { report(error); return }
        guard !screenLocked else { return }
        var application: AudioApplication?
        if case .application(let app) = target { application = app }
        if automatic {
            guard let application, plan == nil, !localOnly, saved.allowsAutomaticRecording(application.id) else { return }
        }
        let room = target == .none
        let now = Date()
        let fallback = (room ? String(localized: "Conversation") : String(localized: "Meeting")) + " · " + now.formatted(date: .abbreviated, time: .shortened)
        var record = Meeting(title: title.nonEmpty ?? event?.title ?? fallback, origin: room ? .room : .call,
                             appName: application?.name ?? (room ? String(localized: "In person") : String(localized: "Mac audio")), startedAt: now)
        record.calendarTitle = event?.title
        record.captureAppID = application?.id
        record.continuationOf = parent
        record.defaultTitle = title.nonEmpty == nil && event?.title == nil
        record.invitees = event?.names ?? []
        record.state = .recording
        record.localOnly = localOnly
        guard insert(record) else { return }
        let id = record.id
        let live = LiveSession(id: id, app: application, microphone: microphone, room: room,
                               plan: plan, settings: saved)
        live.followsCall = followCall
        if automatic { live.automaticAppID = application?.id }
        session = live
        player.close()
        if let application, followCall { detector.follow(application) }
        panels.dismissPrompt()
        // Countdown and explicitly local recordings never stream. Keep their
        // local captions so a shared cloud default cannot force a full upload.
        let speech = live.usesLocalCaptions && speechStatus == .installed ? saved.speech : nil
        let clipHandler: (@Sendable (RecordedClip) -> Void)?
        if let clips = live.clips {
            clipHandler = { [weak self, weak live] clip in
                if !clips.send(clip) {
                    Task { @MainActor in
                        guard let self, let live else { return }
                        self.stopDelivery(live, reason: ClipFailure.behind.localizedDescription)
                    }
                }
            }
        } else { clipHandler = nil }
        beginCaptioning(live)
        show(id, tab: .transcript)
        live.listener = Task { [weak self, weak live, recorder = live.recorder] in
            for await event in recorder.events {
                guard let self, let live, self.session === live else { return }
                self.receive(event, in: live)
            }
        }
        live.startup = Task {
            defer { live.startup = nil }
            guard session === live, live.phase == .starting else { return }
            do {
                if let plan, plan.mode == .live {
                    let windows = await plan.liveWindows(room: room, microphone: microphone)
                    guard session === live, live.phase == .starting else { return }
                    live.clipSeconds = windows
                }
                guard !screenLocked else {
                    stopRecording(analyze: false)
                    return
                }
                try await live.recorder.start(folder: vault.directory(for: id), target: target,
                                              microphone: microphone, speech: speech,
                                              clipSeconds: live.clipSeconds, clips: clipHandler)
                guard session === live, live.phase == .starting else { return }
                guard !screenLocked else {
                    stopRecording(analyze: false)
                    return
                }
                live.phase = .recording
                if preferences.floatingControls { panels.showControls(self, live: live) }
            } catch {
                guard session === live, live.phase == .starting else { return }
                live.revoke()
                session = nil
                await live.listener?.value
                if let note = meeting(id), note.notes.isEmpty, note.utterances.isEmpty,
                   !AudioTrack.allCases.contains(where: { FileManager.default.fileExists(atPath: vault.audio($0, for: id).path) }) {
                    destroy(.note(id))
                } else {
                    change(id) { $0.state = .interrupted; $0.warn(error.localizedDescription) }
                }
                report(error)
                activate()
            }
        }
    }

    func acceptTurns(_ lines: [VoiceLine], source: AudioSource, in live: LiveSession, references: [KnownVoice]) {
        guard !lines.isEmpty else { live.unresolved = true; return }
        var clipIDs: [Int: String] = [:]
        let clip = live.nextModelClip
        live.nextModelClip += 1
        let mine = source == .microphone && !live.room
        change(live.id, delayed: true) { note in
            for line in lines {
                let label = line.speakerID ?? 0
                let speaker: String
                if mine || !live.settings.matchVoices {
                    speaker = live.speakerIDs[source] ?? note.addSpeaker(isMe: mine)
                    live.speakerIDs[source] = speaker
                } else if label < 0 && label >= -references.count {
                    let person = references[-label - 1]
                    speaker = live.referenceSpeakers[person.id] ?? note.addSpeaker()
                    live.referenceSpeakers[person.id] = speaker
                    if let i = note.speakers.firstIndex(where: { $0.id == speaker }) {
                        note.speakers[i].suggestVoice(person, similarity: nil)
                    }
                } else {
                    live.unresolved = true
                    speaker = clipIDs[label] ?? note.addSpeaker()
                    clipIDs[label] = speaker
                }
                let item = Utterance(speaker: speaker, start: line.start, end: line.end, text: line.text,
                                     track: source == .microphone ? .microphone : .system, overlap: line.overlap,
                                     modelClip: !mine && live.settings.matchVoices && line.modelClip != nil ? clip : nil)
                let index = note.utterances.lastIndex { $0.start <= item.start }.map { $0 + 1 } ?? 0
                note.utterances.insert(item, at: index)
                note.duration = max(note.duration, live.elapsed, line.end)
            }
        }
    }

    func receive(_ event: RecordingEvent, in live: LiveSession) {
        switch event {
        case .levels(let elapsed, let microphone, let system):
            live.updateLevels(elapsed: elapsed, microphone: microphone, system: system)
        case .transcript(let line):
            live.updateInterim(line.isFinal || line.text.isEmpty ? nil : line.text, for: line.source)
            guard line.isFinal, !line.text.trimmed.isEmpty else { return }
            change(live.id, delayed: true) { note in
                let mic = line.source == .microphone
                let speaker = live.speakerIDs[line.source] ?? note.addSpeaker(isMe: mic && !live.room)
                live.speakerIDs[line.source] = speaker
                let item = Utterance(speaker: speaker, start: line.start, end: line.end,
                                     text: line.text, track: mic ? .microphone : .system)
                let index = note.utterances.lastIndex { $0.start <= item.start }.map { $0 + 1 } ?? 0
                note.utterances.insert(item, at: index)
                note.duration = max(note.duration, live.elapsed, line.end)
            }
        case .warning(let message):
            change(live.id) { $0.warn(message) }
        case .failed(let reason):
            live.revoke()
            change(live.id) { $0.warn(reason) }
            stopRecording()
            notice = Notice(message: reason)
        }
    }

    func pauseRecording() {
        guard !screenLocked, let live = session, live.canControl else { return }
        let pause = live.phase == .recording
        live.phase = pause ? .paused : .recording
        Task { await live.recorder.setPaused(pause) }
    }

    func muteRecording() {
        guard !screenLocked, let live = session, live.canControl, live.microphone else { return }
        live.micMuted.toggle()
        Task { [muted = live.micMuted] in await live.recorder.setMicrophoneMuted(muted) }
    }

    func bookmarkRecent() {
        guard !screenLocked, let live = session, live.canControl else { return }
        addBookmark(live.id, at: max(0, live.elapsed - 30))
    }

    func stopRecording(analyze: Bool = true) {
        if !analyze { session?.revoke() }
        guard let live = session, live.ending == nil else { return }
        let wasStarting = live.phase == .starting
        if wasStarting { live.startup?.cancel() }
        live.phase = .stopping
        panels.hideControls()
        live.ending = Task {
            let result = await live.recorder.stop()
            live.clips?.finish()
            await live.listener?.value
            guard session === live else { return }
            let id = live.id
            let files = AudioTrack.allCases.filter { track in
                guard let source = AudioSource(rawValue: track.rawValue) else { return false }
                return result.files[source] != nil
            }
            if wasStarting && files.isEmpty, let placeholder = meeting(id), placeholder.notes.isEmpty,
               placeholder.bookmarks.isEmpty, placeholder.utterances.isEmpty, placeholder.tags.isEmpty,
               !placeholder.pinned, placeholder.recap.isEmpty, placeholder.warnings.isEmpty,
               let vault, !AudioTrack.allCases.contains(where: { FileManager.default.fileExists(atPath: vault.audio($0, for: id).path) }) {
                session = nil
                destroy(.note(id))
                return
            }
            change(id) { note in
                note.duration = max(result.duration, live.elapsed)
                note.tracks = files
                for warning in result.warnings { note.warn(warning) }
                note.state = analyze && !files.isEmpty ? .ready : .interrupted
                if !analyze { note.warn(String(localized: "Your recording is saved. Transcribe it to finish processing.")) }
            }
            session = nil
            if selectedID == id {
                let preview = live.plan?.fullPass == true && live.plan?.engine.supportsTranscriptPreview == true
                let manual = !live.settings.workflow.after.summarize || !preferences.workflow.after.summarize
                tab = analyze && (manual || preview) ? .transcript : .summary
            }
            if analyze {
                if live.plan?.references.isEmpty == false {
                    referenceJobs.insert(id)
                    pendingVoiceSessions[id] = live
                }
                run(id, String(localized: "Finalizing the recording"), journal: live.journal) { [self] in
                    defer {
                        referenceJobs.remove(id)
                        pendingVoiceSessions[id] = nil
                        live.revoke()
                    }
                    if live.captionTask != nil {
                        busy[id] = String(localized: "Finishing the remaining audio clips…")
                        try await live.finishCaptions()
                        busy[id] = String(localized: "Finalizing the recording")
                    }
                    try await prepareTracks(id, settings: live.settings)
                    try await compressTracks(id, settings: live.settings)
                    if let parent = meeting(id)?.continuationOf {
                        try await finishContinuation(live, parent: parent)
                    } else { try await finishCapture(live) }
                }
            }
        }
    }

    func handleSessionEvent(_ name: Notification.Name) {
        let action = sessionGate.receive(name)
        guard action != .none else { return }
        meetingVoiceCache = nil
        clearAudit()
        server.disconnectClients()
        panels.dismissPrompt()
        for id in jobs.keys { cancel(id) }
        player.pause()
        referencePlayer.stop()

        guard let live = session else { return }
        // Only an established recording may survive a screen lock. In particular,
        // never let a pending permission request start capture behind the lock.
        guard action == .protect, live.canControl else {
            stopRecording(analyze: false)
            return
        }
        if live.clips != nil {
            stopDelivery(live, reason: String(localized: "Captioning paused for privacy."))
        } else if live.automaticAppID != nil {
            live.revoke()
        }
    }
}
