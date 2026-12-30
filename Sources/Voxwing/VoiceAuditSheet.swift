import FinchEngine
import SwiftUI

extension Utterance.VoiceIssue {
    var title: String {
        switch self {
        case .different: String(localized: "Different speaker")
        case .overlap: String(localized: "Overlap")
        case .exchange: String(localized: "Rapid exchange")
        case .unclear: String(localized: "Unclear audio")
        }
    }
}

struct VoiceAuditSheet: View {
    let app: Workspace
    let session: VoiceAuditSession
    let result: SpeakerRecognition
    @Environment(\.dismiss) private var dismiss
    @State private var expanded = false
    @State private var queue: [SpeakerRecognition.Prompt] = []
    @State private var answers: [VoiceAnswer] = []
    @State private var saving = false
    @State private var failedSave = false
    @State private var name = ""
    @State private var contact: UUID?
    @State private var enroll = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if saving || failedSave {
                if saving {
                    ProgressView(app.busy[session.source.id] ?? String(localized: "Identify speakers"))
                    Button(String(localized: "Cancel")) { app.jobs[session.source.id]?.cancel() }
                } else {
                    Text(String(localized: "Changes not saved. Your answers are still here."))
                    HStack {
                        Button(String(localized: "Discard and close")) { dismiss() }
                        Button(String(localized: "Retry")) { submit() }
                    }
                }
            } else if let item = queue.first { review(item) } else { overview }
            if session.failed { Text(String(localized: "Audio unavailable")).foregroundStyle(.orange) }
        }
        .padding(26).frame(width: 630)
        .interactiveDismissDisabled(!answers.isEmpty)
        .onChange(of: app.busy[session.source.id]) { _, value in
            guard saving, value == nil else { return }
            saving = false
            if let (updated, enhanced) = app.pendingRecognition.removeValue(forKey: session.source.id),
               let note = app.meeting(session.source.id) {
                app.voiceAudit = VoiceAuditSession(source: note, report: .empty, enhanced: enhanced)
                app.recognition = updated
                answers = []
            } else { failedSave = true }
        }
        .onDisappear { session.stop() }
    }

    private func play(_ clip: VoiceAudit.Clip) -> some View {
        Button {
            if session.playing == clip.id { session.stop() } else { session.play([clip], app: app) }
        } label: {
            Image(systemName: session.playing == clip.id ? "stop.circle.fill" : "play.circle.fill")
                .font(.title).foregroundStyle(Color.accentColor)
        }.buttonStyle(.plain).accessibilityLabel(String(localized: "Play excerpt"))
    }

    private var overview: some View {
        Group {
            Label(String(localized: "Speaker identification complete"), systemImage: "waveform.badge.checkmark")
                .font(.title2.bold())
            Text(String(format: String(localized: "%lld speakers · %lld turns compared · %lld reassigned"),
                        result.people.count, result.checked, result.changed)).foregroundStyle(.secondary)
            Text(String(format: String(localized: "All turns · %lld"), result.total)).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    let counts = [result.assigned, result.unresolved, result.excluded]
                    let colors: [Color] = [.cyan, .orange, .secondary]
                    colors[index].frame(width: 578 * CGFloat(counts[index]) / CGFloat(max(1,result.total)))
                }
            }.frame(height: 7).clipShape(Capsule())
            HStack(spacing: 18) {
                stat("Assigned", result.assigned, .cyan)
                stat("Unverified", result.unresolved, .orange)
                stat("Short turns & noise", result.excluded, .secondary)
            }
            if result.missingProfiles > 0 {
                Text(String(format: String(localized: "%lld contacts need reference audio."), result.missingProfiles))
                    .font(.callout).foregroundStyle(.orange)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if result.prompts.isEmpty {
                        Text(String(localized: "No clear, unidentified excerpts to review.")).foregroundStyle(.secondary)
                    } else {
                        Text(String(localized: "Recommended for voice contacts")).font(.headline)
                        ForEach(result.prompts) { item in
                            HStack(spacing: 12) {
                                play(item.clip)
                                Text(ClockText.time(item.clip.range.lowerBound)).monospacedDigit()
                                VStack(alignment: .leading) {
                                    Text(item.conflict ? String(localized: "Similar to multiple speakers") : String(localized: "Unidentified voice"))
                                    Text(String(format: String(localized: "Quality %lld · %lld similar turns"), item.quality, item.count))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(String(localized: "Review")) { begin(item) }
                            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    if !result.people.isEmpty {
                        DisclosureGroup(String(localized: "Identified speakers"), isExpanded: $expanded) {
                            ForEach(result.people) { person in
                                HStack {
                                    play(person.example)
                                    Text(person.name).lineLimit(1)
                                    Spacer()
                                    Text(String(format: String(localized: "%lld turns"), person.count)).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
            }.frame(height: 258)
            Divider()
            HStack {
                Spacer()
                if let first = result.prompts.first {
                    Button(String(localized: "Later")) { dismiss() }
                    Button(String(format: String(localized: "Start review (%lld)"), result.prompts.count)) { begin(first) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(String(localized: "Done")) { dismiss() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func stat(_ label: String.LocalizationValue, _ count: Int, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(String(localized: label))
            Text(count.formatted()).bold()
        }
    }

    private func begin(_ first: SpeakerRecognition.Prompt) {
        session.stop()
        queue = [first] + result.prompts.filter { $0.id != first.id }
    }

    @ViewBuilder private func review(_ item: SpeakerRecognition.Prompt) -> some View {
        HStack {
            Text(String(localized: "Who is speaking?")).font(.title2.bold())
            Spacer()
            Text("\(result.prompts.count - queue.count + 1) / \(result.prompts.count)").monospacedDigit()
        }
        HStack {
            play(item.clip)
            Text(ClockText.time(item.clip.range.lowerBound)).monospacedDigit()
            Text(session.source.utterances.first { $0.id == item.id }?.text ?? "").lineLimit(4)
        }.padding().frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        HStack {
            Menu(String(localized: "Choose name")) {
                ForEach(app.knownVoices) { person in
                    Button(person.displayName) { contact = person.id; name = person.name }
                }
                let choices = Set(session.source.speakers.filter(\.isIndividual).map(\.name) + answers.map(\.name))
                ForEach(choices.subtracting(app.knownVoices.map(\.name)).filter { !$0.isEmpty }.sorted(), id: \.self) { value in
                    Button(value) { contact = nil; name = value }
                }
            }.fixedSize()
            TextField(String(localized: "Name"), text: Binding(get: { name }, set: { name = $0; contact = nil }))
        }
        let matches = app.knownVoices.filter { $0.name == name.trimmed }
        if matches.count > 1 && contact == nil {
            Text(String(localized: "Choose a specific contact for this name.")).foregroundStyle(.orange)
        }
        Toggle(String(localized: "Also add this excerpt to voice contacts"), isOn: $enroll)
        Text(String(localized: "Only confirmed excerpts become samples. After the last item, all turns are compared again."))
            .font(.callout).foregroundStyle(.secondary)
        Divider()
        HStack {
            Button(String(localized: "Discard and close")) { dismiss() }
            Spacer()
            Button(String(localized: "Skip")) { advance() }
            Button(queue.count == 1 ? String(localized: "Confirm and identify again") : String(localized: "Confirm and continue")) {
                answers.append(.init(clip: item.clip, name: name.trimmed, contact: contact ?? matches.first?.id, enroll: enroll))
                advance()
            }.buttonStyle(.borderedProminent).disabled(name.trimmed.isEmpty || (matches.count > 1 && contact == nil))
        }
    }

    private func advance() {
        session.stop()
        name = ""
        contact = nil
        queue.removeFirst()
        if queue.isEmpty {
            if answers.isEmpty { dismiss() } else { submit() }
        }
    }

    private func submit() {
        do {
            try app.submitAnswers(session.source, answers: answers)
            failedSave = false
            saving = true
        } catch { failedSave = true }
    }
}
