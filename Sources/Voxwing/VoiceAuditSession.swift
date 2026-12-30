import AVFoundation
import FinchEngine
import SwiftUI

@MainActor @Observable
final class VoiceAuditSession: Identifiable {
    let id = UUID()
    let source: Meeting
    let report: VoiceAudit
    let enhanced: Bool
    private(set) var playing: UUID?
    private(set) var failed = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?

    init(source: Meeting, report: VoiceAudit, enhanced: Bool) {
        self.source = source
        self.report = report
        self.enhanced = enhanced
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        playing = nil
        failed = false
    }

    func play(_ clips: [VoiceAudit.Clip], app: Workspace) {
        stop()
        guard let vault = app.vault, !app.screenLocked else { return }
        app.player.pause()
        app.referencePlayer.stop()
        task = Task { [self] in
            defer {
                if !Task.isCancelled {
                    playing = nil
                    player = nil
                    task = nil
                }
            }
            do {
                for clip in clips {
                    try Task.checkCancellation()
                    playing = clip.id
                    let data = try await Self.audio(clip, source: source, vault: vault, enhanced: enhanced)
                    try Task.checkCancellation()
                    guard !app.screenLocked else { return }
                    let sound = try AVAudioPlayer(data: data)
                    player = sound
                    guard sound.play() else { throw VoiceError.invalidAudio }
                    while sound.isPlaying { try await Task.sleep(for: .milliseconds(40)) }
                    if clip.id != clips.last?.id { try await Task.sleep(for: .milliseconds(230)) }
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    @concurrent nonisolated static func audio(_ clip: VoiceAudit.Clip, source: Meeting, vault: NotebookVault,
                                              enhanced: Bool) async throws -> Data {
        let samples = try VoiceAudit.samples(clip, note: source, vault: vault, enhanced: enhanced)
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        guard peak.isFinite, peak > 0 else { throw VoiceError.invalidAudio }
        let gain = min(12, 0.68 / peak)
        let pcm = samples.enumerated().map { i, value -> Int16 in
            let envelope = Float(min(i, samples.count - i - 1, 220)) / 220
            return value.isFinite ? Int16(value * gain * envelope * 32767) : 0
        }
        return RecordedClip.wav(pcm: pcm.withUnsafeBytes { Data($0) })
    }
}

extension Workspace {
    func clearAudit() {
        voiceAudit?.stop()
        voiceAudit = nil
    }

    func startVoiceAudit(_ note: Meeting) {
        let id = note.id
        guard !screenLocked, !demo, session == nil, let vault, auditing == nil, jobs[id] == nil,
              note.state != .recording, !note.tracks.isEmpty else { return }
        guard installed.contains(.speakers), installed.contains(.turnReview) else {
            notify(String(localized: "Install speaker recognition and voice review in Settings → Voices."), icon: "info.circle")
            return
        }
        guard !voiceStorageError else {
            notify(String(localized: "Voice contacts unavailable. Cannot check protected samples."), icon: "exclamationmark.triangle")
            return
        }
        guard note.speakers.filter({ !$0.isMe && $0.isIndividual && !$0.name.trimmed.isEmpty }).count >= 2 else {
            notify(String(localized: "Name at least two speakers in this recording first."), icon: "person.2")
            return
        }
        clearAudit()
        let contacts = knownVoices
        let timelines = voiceSourceTimelines
        let enhanced = preferences.workflow.voicesEnhanced
        let backend = preferences.voiceBackend
        auditing = id
        run(id, String(localized: "Checking speaker groups on this Mac")) { [self] in
            defer { auditing = nil }
            let report = try await VoiceAudit.run(note, vault: vault, directory: contacts, timelines: timelines,
                                                  enhanced: enhanced, backend: backend, progress: progress(id))
            try Task.checkCancellation()
            guard !screenLocked, meeting(id) == note, knownVoices == contacts,
                  preferences.voiceBackend == backend, preferences.workflow.voicesEnhanced == enhanced
            else { throw WorkflowError.edited }
            voiceAudit = VoiceAuditSession(source: note, report: report, enhanced: enhanced)
            if selectedID != id || tab != .transcript {
                notify(String(localized: "Listening review ready in Transcript"))
            }
        }
    }

    func saveAudit(_ audit: VoiceAuditSession, decisions: [UUID: VoiceAudit.Decision]) throws {
        guard voiceAudit === audit, !voiceStorageError, jobs[audit.source.id] == nil,
              let next = audit.report.applying(decisions, to: audit.source, directory: knownVoices,
                                               timelines: voiceSourceTimelines) else { throw WorkflowError.edited }
        try commitGrouping(next, replacing: audit.source)
        clearAudit()
        rematchAfterReview(next, audit: audit.report, enhanced: audit.enhanced)
    }

    private func rematchAfterReview(_ saved: Meeting, audit: VoiceAudit, enhanced: Bool) {
        guard let vault, installed.contains(.turnReview) else {
            notify(String(localized: "Review saved. Install voice review to rematch."), icon: "info.circle")
            return
        }
        let id = saved.id
        let contacts = knownVoices
        let timelines = voiceSourceTimelines
        let backend = preferences.voiceBackend
        let index: MeetingVoiceIndex
        if let cache = meetingVoiceCache, cache.meetingID == id, cache.backend == backend {
            index = cache
        } else {
            index = MeetingVoiceIndex(meetingID: id, backend: backend)
        }
        run(id, String(localized: "Rematching this meeting on this Mac")) { [self] in
            do {
                let (result, updated) = try await index.classify(saved, vault: vault, enhanced: enhanced,
                    directory: contacts, timelines: timelines, audit: audit, progress: progress(id))
                try Task.checkCancellation()
                guard !screenLocked, !voiceStorageError, contacts == knownVoices,
                      voiceSourceTimelines == timelines, installed.contains(.turnReview),
                      preferences.voiceBackend == backend, preferences.workflow.voicesEnhanced == enhanced,
                      let summary = result.meeting.auditRematch else { throw WorkflowError.edited }
                try commitGrouping(result.meeting, replacing: saved)
                if selectedID == id { meetingVoiceCache = updated }
                if summary.checked == 0 {
                    notify(String(localized: "Review saved. No other turns could be compared."), icon: "info.circle")
                } else {
                    notify(String(format: String(localized: "Checked %@ · corrected %@ · uncertain %@"),
                                  summary.checked.formatted(), summary.changed.count.formatted(), summary.uncertain.count.formatted()))
                }
            } catch {
                guard !screenLocked else { return }
                if Task.isCancelled {
                    notify(String(localized: "Rematch cancelled. Your review was saved."), icon: "info.circle")
                } else {
                    notify(String(format: String(localized: "Review saved. Rematch skipped. %@"), error.localizedDescription),
                           icon: "exclamationmark.triangle")
                }
            }
        }
    }
}
