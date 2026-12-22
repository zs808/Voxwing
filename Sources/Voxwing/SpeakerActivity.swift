import FinchEngine
import SwiftUI

enum SpeakerGroup: Hashable {
    case voices, main, brief, short, mixed, noise, all

    var title: String {
        switch self {
        case .voices: String(localized: "Speakers")
        case .main: String(localized: "Main")
        case .brief: String(localized: "Occasional")
        case .short: String(localized: "Short turns")
        case .mixed: String(localized: "Mixed")
        case .noise: String(localized: "Noise")
        case .all: String(localized: "All")
        }
    }
}

/// Compute the groups once per meeting view, independently of search and playback.
struct SpeakerActivity {
    struct Stats {
        var turns = 0
        var seconds = 0.0
        var edited = false
        private var missingTimes = false
        private var characters = 0

        mutating func add(_ line: Utterance, clockOnly: Bool) {
            turns += 1
            edited = edited || line.edited
            // Text imports may span the entire gap to the next speaker.
            if clockOnly || line.end <= line.start { missingTimes = true }
            else { seconds += line.end - line.start }
            if turns <= 2 && characters <= 80 {
                characters += line.text.prefix(81 - characters).count
            }
        }

        var isBrief: Bool { turns <= 2 && seconds < 15 && (!missingTimes || characters <= 80) }

        var detail: String {
            let count = turns == 1 ? String(localized: "1 turn")
                : String(format: String(localized: "%@ turns"), turns.formatted())
            return missingTimes || seconds <= 0 ? count : count + " · " + ClockText.time(seconds)
        }
    }

    private let speakers: [Speaker]
    private(set) var stats: [String: Stats] = [:]
    private var categories: [String: SpeakerGroup] = [:]
    private var counts: [SpeakerGroup: Int] = [:]
    private var groupsWithShorts: Set<String> = []
    let active: Bool
    let shorts: Set<UUID>

    init(_ note: Meeting, preview: Bool = false) {
        active = note.state != .recording && !preview && !note.speakers.isEmpty
        shorts = active ? note.shortTurnIDs : []
        speakers = active ? note.visibleSpeakers(excluding: shorts) : note.speakers
        guard active else { return }
        let clockOnly = note.transcriptClockStart != nil
        counts[.short] = shorts.count
        for line in note.utterances {
            if shorts.contains(line.id) {
                groupsWithShorts.insert(line.speaker)
                continue
            }
            stats[line.speaker, default: Stats()].add(line, clockOnly: clockOnly)
        }
        for person in speakers {
            let group: SpeakerGroup
            if person.isNoise { group = .noise }
            else if person.isMixed { group = .mixed }
            else { group = (stats[person.id] ?? Stats()).isBrief ? .brief : .main }
            categories[person.id] = group
            counts[group, default: 0] += 1
        }
        counts[.all] = speakers.count
        counts[.voices] = speakers.count - count(.noise)
    }

    func count(_ group: SpeakerGroup) -> Int { counts[group, default: 0] }

    var groups: [SpeakerGroup] {
        guard active else { return [.voices] }
        var result: [SpeakerGroup] = [.voices]
        if count(.main) > 0 && (count(.brief) > 0 || count(.mixed) > 0) { result.append(.main) }
        if count(.brief) > 0 && count(.voices) > 1 { result.append(.brief) }
        if !shorts.isEmpty { result.append(.short) }
        if count(.mixed) > 0 { result.append(.mixed) }
        if count(.noise) > 0 {
            result.append(.noise)
            if count(.voices) > 0 || !shorts.isEmpty { result.append(.all) }
        }
        return result
    }

    func resolved(_ group: SpeakerGroup) -> SpeakerGroup {
        groups.contains(group) ? group : .voices
    }

    func includes(_ id: String, in group: SpeakerGroup) -> Bool {
        switch group {
        case .all: true
        case .voices: categories[id] != .noise
        default: categories[id] == group
        }
    }

    func members(_ group: SpeakerGroup) -> [Speaker] {
        if group == .short { return [] }
        if group == .all || group == .voices && count(.noise) == 0 { return speakers }
        return speakers.filter { includes($0.id, in: group) }
    }

    func revealing(_ id: String, from group: SpeakerGroup) -> SpeakerGroup {
        if includes(id, in: group) { return group }
        return categories[id] == .noise ? .noise : .voices
    }

    // Keep named, suggested, edited and personal labels out of batch marking.
    var batchCandidates: [String] {
        speakers.compactMap { person in
            guard person.needsName, person.suggestedName == nil, categories[person.id] == .brief,
                  !groupsWithShorts.contains(person.id), let info = stats[person.id], !info.edited else { return nil }
            return person.id
        }
    }

    func label(_ group: SpeakerGroup) -> String {
        if group == .short { return String(format: String(localized: "%@ short turns"), shorts.count.formatted()) }
        if group == .voices && !shorts.isEmpty && count(.voices) == 0 { return String(localized: "Transcript") }
        let title = group == .voices && count(.noise) == 0 && shorts.isEmpty ? SpeakerGroup.all.title : group.title
        return title + " " + count(group).formatted()
    }
}

extension Workspace {
    /// A manual scan also works on historical meetings without running a model.
    /// Match voices first, so a quiet but recognized guest stays in Speakers.
    @discardableResult
    func classifyBackgroundNoise(_ id: UUID, settings: Preferences? = nil) async throws -> Int {
        try Task.checkCancellation()
        guard !screenLocked, !demo, !voiceStorageError, let vault, let note = meeting(id),
              note.state != .recording, !note.tracks.isEmpty, !note.utterances.isEmpty,
              note.speakers.contains(where: \.canDetectNoise) else { return 0 }
        if let settings, !settings.detectsNoise(for: note) { return 0 }
        let contacts = knownVoices
        let matches = try await BackgroundNoise.detect(note, vault: vault, directory: contacts,
                                                        timelines: voiceSourceTimelines)
        try Task.checkCancellation()
        guard !matches.isEmpty, !screenLocked, !voiceStorageError, knownVoices == contacts,
              let current = meeting(id), current == note else { return 0 }
        change(id) { next in
            for i in next.speakers.indices {
                if let gap = matches[next.speakers[i].id] {
                    next.speakers[i].markBackgroundNoise(gapDB: gap)
                }
            }
        }
        guard !dirty.contains(id) else { throw WorkflowError.unsaved }
        return matches.count
    }

    func scanBackgroundNoise(_ id: UUID) {
        run(id, String(localized: "Checking for quiet background noise")) { [self] in
            let count = try await classifyBackgroundNoise(id)
            notify(count == 0 ? String(localized: "No additional background noise found.")
                   : String(format: String(localized: "Moved %@ speaker labels to Noise. Listen or restore there."), count.formatted()))
        }
    }

    func markNoise(_ value: Bool, speakers ids: Set<String>, in note: Meeting) {
        guard !ids.isEmpty, !screenLocked, busy[note.id] == nil, let current = meeting(note.id),
              current.state != .recording, current.speakers == note.speakers, current.utterances == note.utterances
        else { return }
        change(note.id) { meeting in
            if value, meeting.meetingVoiceSamples != nil {
                let removed = Set(meeting.utterances.filter { ids.contains($0.speaker) }.map(\.id))
                meeting.replaceMeetingSamples([], replacing: removed)
            }
            for index in meeting.speakers.indices where ids.contains(meeting.speakers[index].id) {
                if !value && !meeting.tracks.isEmpty {
                    meeting.speakers[index].restoreFromNoise()
                } else {
                    meeting.speakers[index].isNoise = value
                }
                let id = meeting.speakers[index].id
                meeting.voiceChecks?.removeAll { $0.speaker == id }
            }
        }
        if !dirty.contains(note.id) {
            if value {
                retireLearning(in: note.id, lines: Set(note.utterances.lazy.filter { ids.contains($0.speaker) }.map(\.id)))
            }
            notify(value ? String(localized: "Marked as noise. Restore from Noise at any time.")
                   : String(localized: "Restored to speakers"))
        }
    }

    func markMixed(_ value: Bool, speaker: Speaker, in note: Meeting) {
        guard !screenLocked, busy[note.id] == nil, let current = meeting(note.id),
              current.state != .recording, current.speaker(speaker.id) == speaker,
              current.utterances == note.utterances, speaker.isMixed != value,
              let i = current.speakers.firstIndex(where: { $0.id == speaker.id }) else { return }
        change(note.id) { meeting in
            meeting.speakers[i].isMixed = value
        }
        if !dirty.contains(note.id) {
            if value && selectedID == note.id { speakerGroup = .voices }
            notify(value ? String(localized: "Marked as mixed. The next recap will use each turn in context.")
                         : String(localized: "Restored to speakers"))
        }
    }
}

struct MixedAction: View {
    let app: Workspace
    let note: Meeting
    let speaker: Speaker
    var closeSheet = false

    var body: some View {
        Button(speaker.isMixed ? String(localized: "Unmark mixed group") : String(localized: "Mark as mixed group"),
               systemImage: speaker.isMixed ? "arrow.uturn.backward" : "person.2") {
            app.markMixed(!speaker.isMixed, speaker: speaker, in: note)
            if closeSheet { app.sheet = nil }
        }
        .disabled(note.state == .recording || app.busy[note.id] != nil)
        .help(String(localized: "Keep these turns in recaps. The model considers each turn in context."))
    }
}

struct NoiseAction: View {
    let app: Workspace
    let note: Meeting
    let speaker: Speaker
    var closeSheet = false

    var body: some View {
        Button(speaker.isNoise ? String(localized: "Restore as speaker") : String(localized: "Mark as noise"),
               systemImage: speaker.isNoise ? "arrow.uturn.backward" : "speaker.slash") {
            app.markNoise(!speaker.isNoise, speakers: [speaker.id], in: note)
            if closeSheet { app.sheet = nil }
        }
        .disabled(note.state == .recording || app.busy[note.id] != nil)
    }
}
