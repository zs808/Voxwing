import FinchEngine
import SwiftUI

extension Workspace {
    func canUseMeetingVoices(_ note: Meeting) -> Bool {
        !demo && !screenLocked && !voiceStorageError && installed.contains(.turnReview) &&
            note.state == .ready && !note.tracks.isEmpty && busy[note.id] == nil
    }

    /// Save the user's selections independently of inference. Cancellation or
    /// undo of the automatic part must keep the manual name and chosen audio.
    func selectMeetingVoices(_ id: UUID, samples: Set<UUID>, replacing old: Set<UUID>, targets: Set<String>) {
        guard let current = meeting(id), canUseMeetingVoices(current), !dirty.contains(id), let vault else { return }
        let allowed = current.meetingVoiceChoices
        let requested = Set(targets.flatMap { allowed[$0]?.map(\.id) ?? [] })
        guard samples.isSubset(of: requested), targets.allSatisfy({ speaker in
            allowed[speaker]?.contains(where: { samples.contains($0.id) }) == true
        }) else { report(MeetingVoiceIndex.Failure.invalidSample); return }
        var source = current
        source.replaceMeetingSamples(samples, replacing: old)
        let enhanced = preferences.workflow.voicesEnhanced
        let backend = preferences.voiceBackend
        if source != current {
            do { try commitGrouping(source, replacing: current) }
            catch { report(error); return }
        }
        guard !targets.isEmpty, source.meetingVoiceSamples != nil else {
            if meetingVoiceCache?.meetingID == id { meetingVoiceCache = nil }
            return
        }
        let index: MeetingVoiceIndex
        if let cached = meetingVoiceCache, cached.meetingID == id, cached.backend == backend {
            index = cached
        } else {
            index = MeetingVoiceIndex(meetingID: id, backend: backend)
        }
        let contacts = knownVoices
        let timelines = voiceSourceTimelines
        run(id, String(localized: "Matching voices in this meeting")) { [self, source] in
            let (result, updated) = try await index.classify(source, targets: targets, vault: vault,
                enhanced: enhanced, directory: contacts, timelines: timelines, progress: progress(id))
            try Task.checkCancellation()
            guard !screenLocked, !voiceStorageError, installed.contains(.turnReview), contacts == knownVoices,
                  meeting(id) == source, !dirty.contains(id), preferences.voiceBackend == backend,
                  preferences.workflow.voicesEnhanced == enhanced else { throw WorkflowError.edited }
            if selectedID == id { meetingVoiceCache = updated }
            guard result.changed > 0 else {
                notify(String(localized: "Samples saved for this meeting. No other clear matches."), icon: "info.circle.fill")
                return
            }
            try commitGrouping(result.meeting, replacing: source)
            notify(String(format: String(localized: "Moved %@ matching turns in this meeting. Undo in Transcript."),
                          result.changed.formatted()))
        }
    }
}

/// Fixed-height rows avoid relayout of long speaker groups during playback.
struct MeetingSampleRow: View {
    let app: Workspace
    let note: Meeting
    let line: Utterance
    let label: String
    @Binding var selected: Bool
    let playback: Playback
    @Binding var listening: UUID?

    var body: some View {
        HStack(spacing: 9) {
            Toggle(isOn: $selected) {
                HStack(spacing: 7) {
                    Text(label).lineLimit(1).layoutPriority(1)
                    Text(ClockText.time(line.start)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    Text(line.text).lineLimit(1).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.toggleStyle(.checkbox)
            let active = listening == line.id && playback.playing
            Button {
                if active { playback.pause(); return }
                guard !app.screenLocked, let vault = app.vault else { return }
                app.player.pause()
                app.referencePlayer.stop()
                var source = note
                source.tracks = [line.track]
                do {
                    playback.close()
                    try playback.load(source, from: vault, preferEnhanced: app.preferences.workflow.voicesEnhanced)
                    listening = line.id
                    playback.play(from: line.start, for: min(10, line.end-line.start))
                } catch { app.report(error) }
            } label: {
                Label(active ? String(localized: "Pause") : String(localized: "Listen"),
                      systemImage: active ? "pause.circle.fill" : "play.circle")
                    .labelStyle(.iconOnly).font(.title3)
            }.buttonStyle(.link)
        }.frame(height: 24)
    }
}

struct MeetingSamplePicker: View {
    let app: Workspace
    let note: Meeting
    let options: [Utterance]
    let current: UUID?
    @Binding var samples: Set<UUID>
    let playback: Playback
    @Binding var listening: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SheetList(horizontal: 8, vertical: 3) {
                ForEach(options) { line in
                    MeetingSampleRow(app: app, note: note, line: line,
                        label: current == line.id ? String(localized: "This turn") : String(localized: "Group sample"),
                        selected: $samples[includes: line.id], playback: playback, listening: $listening)
                }
            }
            .frame(height: min(126, CGFloat(options.count * 32 + 6)))
            .background(.background.secondary, in: .rect(cornerRadius: 10))
            Hint(String(format: String(localized: "%@ selected. Check only voices you recognize. Samples stay in this meeting."),
                        samples.count.formatted()))
        }
    }
}
