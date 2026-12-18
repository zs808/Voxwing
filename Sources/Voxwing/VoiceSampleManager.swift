import FinchEngine
import SwiftUI

extension Workspace {
    func saveCleanedVoice(_ original: KnownVoice, originals: Set<Int>, learned: Set<Int>) throws {
        guard !screenLocked, !voiceStorageError, let vault, !demo,
              let i = knownVoices.firstIndex(of: original),
              originals.isSubset(of: Set(original.samples.indices)), originals.count < original.samples.count,
              learned.isSubset(of: Set((original.corrections ?? []).indices)) else { throw WorkflowError.edited }
        var updated = knownVoices
        updated[i].removeSamples(originals)
        for index in learned.sorted(by: >) { updated[i].corrections?.remove(at: index) }
        if updated[i].corrections?.isEmpty == true { updated[i].corrections = nil }
        try vault.saveVoices(updated)
        knownVoices = updated
    }
}

struct VoiceSampleManager: View {
    let app: Workspace
    @State private var original: KnownVoice
    @State private var info: VoiceQuality.Summary
    @State private var ratings: [Int: VoiceQuality.Rank] = [:]
    @State private var linking: Task<Void, Never>?
    @State private var linkStatus = ""
    @Environment(\.dismiss) private var dismiss
    @State private var originals: Set<Int> = []
    @State private var learned: Set<Int> = []
    @State private var audio = Playback()
    @State private var active: UUID?
    @State private var error = ""

    init(app: Workspace, original: KnownVoice) {
        self.app = app
        _original = State(initialValue: original)
        _info = State(initialValue: VoiceQuality.assess(original, in: app.knownVoices))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(original.displayName, systemImage: "person.wave.2").font(.title2.bold()).lineLimit(1)
                Spacer()
                Text(String(format: String(localized: "Coverage %@/100"), "\(info.score)"))
                    .font(.headline.monospacedDigit()).foregroundStyle(.tint)
            }
            VStack(alignment: .leading, spacing: 7) {
                ProgressView(value: Double(info.score), total: 100)
                Text(info.advice).fontWeight(.medium)
                Text(String(format: String(localized: "Distinct clips %@ · Source meetings %@ · Review samples %@"),
                    "\(info.distinct)", "\(info.meetings)", "\(info.confirmed)"))
                Hint(String(localized: "Coverage is a guide, not accuracy. Samples 30 · Meetings 20 · Consistency 20 · Separation 10 · Review readiness 20."))
            }
            HStack {
                if original.referenceMP3 != nil {
                    Button(app.referencePlayer.contactID == original.id ? String(localized: "Stop") :
                           String(localized: "Listen to voice reference"), systemImage: "play.circle") {
                        audio.close()
                        do { try app.referencePlayer.toggle(original) } catch { self.error = error.localizedDescription }
                    }.buttonStyle(.link)
                }
                Spacer()
                if linking != nil {
                    ProgressView().controlSize(.small)
                    Button(String(localized: "Cancel")) { linking?.cancel() }
                } else if original.samples.indices.contains(where: { original.evidence?[$0] == nil }) {
                    Button(String(localized: "Link original recordings"), systemImage: "link") { link() }
                        .disabled(app.demo || app.voiceStorageError || !app.installed.contains(.speakers))
                }
            }
            if !linkStatus.isEmpty { Hint(linkStatus) }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(original.samples.indices, id: \.self) { i in
                        row(i, item: original.evidence?[i], correction: false)
                        Divider()
                    }
                    ForEach((original.corrections ?? []).indices, id: \.self) { i in
                        row(i, item: original.corrections?[i].evidence, correction: true)
                        Divider()
                    }
                }.padding(.horizontal, 14)
            }.frame(height: 232).background(.background.secondary, in: .rect(cornerRadius: 12))
            Hint(String(localized: "Higher self and lower rival scores are better. A dash means no comparison. Keep at least one original sample."))
            if let index = original.referenceSample, originals.contains(index) {
                Text(String(localized: "This will also remove its shared reference audio.")).foregroundStyle(.orange)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).lineLimit(2) }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(format: String(localized: "Remove selected (%@)"), "\(originals.count + learned.count)"),
                       role: .destructive) {
                    do {
                        try app.saveCleanedVoice(original, originals: originals, learned: learned)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(linking != nil || (originals.isEmpty && learned.isEmpty))
            }
        }.frame(width: 510).padding(22)
        .task(id: original) { await scoreLinkedAudio() }
        .onDisappear { linking?.cancel(); audio.close(); app.referencePlayer.stop() }
        .onChange(of: app.screenLocked) { if app.screenLocked { dismiss() } }
    }

    private func link() {
        guard linking == nil, app.knownVoices.contains(original) else { return }
        error = ""
        linkStatus = ""
        linking = Task {
            defer { linking = nil }
            do {
                let count = try await app.fillVoiceReferences([original.id], linksOnly: true) { _, _ in }
                try Task.checkCancellation()
                guard let current = app.knownVoices.first(where: { $0.id == original.id }),
                      current.samples == original.samples, current.corrections == original.corrections else {
                    throw Workspace.WorkflowError.edited
                }
                original = current
                info = VoiceQuality.assess(current, in: app.knownVoices)
                linkStatus = count == 0 ? String(localized: "No exact match. Choose a clip with Add voices from meeting.") :
                    String(format: String(localized: "Linked %@ samples to their recordings."), "\(count)")
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func scoreLinkedAudio() async {
        guard let vault = app.vault, !app.screenLocked else { return }
        let person = original
        let clips = person.samples.indices.map { person.evidence?[$0] } + (person.corrections ?? []).map(\.evidence)
        for (i, item) in clips.enumerated() {
            guard !Task.isCancelled, !app.screenLocked else { return }
            guard let item, item.rating == nil, let note = app.meeting(item.source) else { continue }
            let rank = await EnrollmentClip.rating(item, note: note, vault: vault, person: person, directory: app.knownVoices)
            if !Task.isCancelled { ratings[i] = rank }
        }
    }

    private func row(_ i: Int, item: KnownVoice.Evidence?, correction: Bool) -> some View {
        let marked = correction ? learned.contains(i) : originals.contains(i)
        let position = correction ? original.samples.count + i : i
        let title = correction ? String(localized: "Learned sample %@") : String(localized: "Sample %@")
        let source = item.flatMap { app.meeting($0.source) }
        return HStack(spacing: 10) {
            Toggle(String(localized: "Remove"), isOn: Binding(get: { marked }, set: { selected in
                if correction {
                    if selected { learned.insert(i) } else { learned.remove(i) }
                } else if selected { originals.insert(i) } else { originals.remove(i) }
            })).toggleStyle(.checkbox)
                .disabled(!correction && !marked && originals.count + 1 >= original.samples.count)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(format: title, "\(i+1)")).fontWeight(.medium).strikethrough(marked)
                    Text(String(format: String(localized: "Self %@ · Rival %@"),
                                score(info.agreement[position]), score(info.rival[position])))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    if let rank = item?.rating ?? ratings[position] {
                        Text(String(format: String(localized: "Audio %@/100 · %@"), "\(rank.score)", rank.reason))
                            .foregroundStyle(rank.issue ? Color.orange : Color.secondary)
                            .monospacedDigit().fixedSize()
                    }
                    if let item, let source, source.tracks.contains(item.track) {
                        Text(ClockText.time(item.start) + " · " + source.title).lineLimit(1).help(source.title)
                    } else {
                        Text(String(localized: "No linked recording"))
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let item, let source, source.tracks.contains(item.track) {
                let playing = active == item.line && audio.playing
                Button(playing ? String(localized: "Stop") : String(localized: "Listen"),
                       systemImage: playing ? "pause.circle.fill" : "play.circle") {
                    app.referencePlayer.stop()
                    app.player.pause()
                    audio.close()
                    guard !playing, let vault = app.vault, !app.screenLocked else { return }
                    do {
                        var copy = source
                        copy.tracks = [item.track]
                        try audio.load(copy, from: vault, preferEnhanced: item.enhanced)
                        audio.play(from: item.start, for: item.seconds)
                        active = item.line
                    } catch { self.error = error.localizedDescription }
                }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.tint).font(.title3)
            }
        }.padding(.vertical, 10)
    }
    private func score(_ value: Float?) -> String { value.map { String(format: "%.2f", $0) } ?? "–" }
}
