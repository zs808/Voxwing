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
    let original: KnownVoice
    let info: VoiceQuality.Summary
    @Environment(\.dismiss) private var dismiss
    @State private var originals: Set<Int> = []
    @State private var learned: Set<Int> = []
    @State private var audio = Playback()
    @State private var active: UUID?
    @State private var error = ""

    init(app: Workspace, original: KnownVoice) {
        self.app = app
        self.original = original
        info = VoiceQuality.assess(original, in: app.knownVoices)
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
            if original.referenceMP3 != nil {
                Button(app.referencePlayer.contactID == original.id ? String(localized: "Stop") :
                       String(localized: "Listen to voice reference"), systemImage: "play.circle") {
                    audio.close()
                    do { try app.referencePlayer.toggle(original) } catch { self.error = error.localizedDescription }
                }.buttonStyle(.link)
            }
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
                }.disabled(originals.isEmpty && learned.isEmpty)
            }
        }.frame(width: 510).padding(22)
        .onDisappear { audio.close(); app.referencePlayer.stop() }
        .onChange(of: app.screenLocked) { if app.screenLocked { dismiss() } }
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
                if let item, let source, source.tracks.contains(item.track) {
                    Text(source.title + " · " + ClockText.time(item.start)).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(String(localized: "No linked recording")).font(.caption).foregroundStyle(.secondary)
                }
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
