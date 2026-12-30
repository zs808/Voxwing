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

struct VoiceMatchProgress: View {
    let phase: SpeakerRecognition.Phase?
    let cancelling: Bool
    let cancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String {
        if cancelling { return String(localized: "Cancelling…") }
        switch phase {
        case .comparing: return String(localized: "Comparing voiceprints")
        case .organizing: return String(localized: "Organizing speaker matches")
        case nil: return String(localized: "Preparing voice comparison")
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "waveform")
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(.blue.gradient)
                .frame(width: 46, height: 46)
                .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                if case let .comparing(current, total) = phase, total > 0, !cancelling {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title).font(.headline)
                        Spacer(minLength: 8)
                        Text(verbatim: "\(current.formatted()) / \(total.formatted())")
                            .monospacedDigit().foregroundStyle(.secondary)
                            .fixedSize().accessibilityHidden(true)
                    }
                    ProgressView(value: Double(current), total: Double(total))
                        .progressViewStyle(.linear)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: current)
                        .accessibilityLabel(title)
                        .accessibilityValue("\(current) / \(total)")
                } else {
                    Text(title).font(.headline)
                    ProgressView().progressViewStyle(.linear).accessibilityLabel(title)
                }
            }
            Button(String(localized: "Cancel"), action: cancel)
                .buttonStyle(.bordered).controlSize(.large).fixedSize()
                .disabled(cancelling)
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
    @State private var enroll = false
    @State private var wholeGroup = false
    @State private var completed = false
    @State private var batchCount = 0
    @State private var filter: SpeakerRecognition.Prompt.Kind?
    @State private var noiseSelection = Set<UUID>()
    @State private var confirmNoise = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if saving || failedSave {
                if saving {
                    VoiceMatchProgress(phase: app.recognitionPhase[session.source.id],
                                       cancelling: app.jobs[session.source.id]?.isCancelled == true) {
                        app.cancel(session.source.id)
                    }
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
        .padding(saving ? 22 : 26).frame(width: saving ? 500 : 630)
        .interactiveDismissDisabled(!answers.isEmpty)
        .onChange(of: app.busy[session.source.id]) { _, value in
            guard saving, value == nil else { return }
            saving = false
            if let (updated, enhanced) = app.pendingRecognition.removeValue(forKey: session.source.id),
               let note = app.meeting(session.source.id) {
                app.voiceAudit = VoiceAuditSession(source: note, report: .empty, enhanced: enhanced)
                app.recognition = updated
                answers = []
                queue = []
                filter = nil
                noiseSelection.removeAll()
                name = ""
                contact = nil
                wholeGroup = false
                enroll = false
                completed = true
                expanded = true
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
            let people = result.people.count == 1 ? String(localized: "1 speaker") :
                String(format: String(localized: "%lld speakers"), result.people.count)
            let checked = result.checked == 1 ? String(localized: "1 turn compared") :
                String(format: String(localized: "%lld turns compared"), result.checked)
            Text(verbatim: "\(people) · \(checked) · V\(session.source.versionNumber)").foregroundStyle(.secondary)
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
                stat("Noise", result.excluded, .secondary)
            }
            if result.missingProfiles > 0 {
                Text(String(format: String(localized: "%lld contacts need reference audio."), result.missingProfiles))
                    .font(.callout).foregroundStyle(.orange)
            }
            Divider()
            if !completed && !result.prompts.isEmpty {
                ViewThatFits(in: .horizontal) {
                    groupFilter.pickerStyle(.segmented).fixedSize()
                    groupFilter.pickerStyle(.menu).frame(maxWidth: 285)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if completed {
                        Text(String(localized: "Review saved in this version. Uncertain turns remain unassigned."))
                            .foregroundStyle(.secondary)
                    } else if visiblePrompts.isEmpty {
                        Text(String(localized: "No clear, unidentified excerpts to review.")).foregroundStyle(.secondary)
                    } else {
                        ForEach(visiblePrompts) { item in
                            HStack(spacing: 12) {
                                if item.deferred && item.count == 1 {
                                    Toggle(String(localized: "Select for noise review"), isOn: Binding(
                                        get: { noiseSelection.contains(item.id) },
                                        set: { if $0 { noiseSelection.insert(item.id) } else { noiseSelection.remove(item.id) } }
                                    )).labelsHidden().toggleStyle(.checkbox)
                                }
                                play(item.clip)
                                Text(ClockText.time(item.clip.range.lowerBound)).monospacedDigit()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.headline).lineLimit(1).help(item.headline)
                                    Text((item.conflictingAudio ? String(localized: "Conflicting matches") : item.kind.title) + " · " + (item.count == 1 ? String(localized: "1 turn") : String(format: String(localized: "%@ turns"), item.count.formatted())))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(String(localized: "Review")) { begin(item, all: false) }
                                    .disabled(!noiseSelection.isEmpty)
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
                                    Text(person.count == 1 ? String(localized: "1 turn") : String(format: String(localized: "%@ turns"), person.count.formatted())).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
            }.frame(height: 258)
            Divider()
            HStack {
                Spacer()
                if completed && !result.prompts.isEmpty {
                    Button(String(localized: "Review remaining groups")) { completed = false }
                }
                if !noiseSelection.isEmpty {
                    Button(String(localized: "Deselect turns")) { noiseSelection.removeAll() }
                    Button(noiseSelection.count == 1 ? String(localized: "Mark 1 turn as noise")
                           : String(format: String(localized: "Mark %lld turns as noise"), noiseSelection.count)) {
                        confirmNoise = true
                    }.confirmationDialog(String(localized: "Mark selected turns as noise?"), isPresented: $confirmNoise,
                                         titleVisibility: .visible) {
                        Button(String(localized: "Mark as noise"), role: .destructive) {
                            answers = result.deferredGroups.filter { $0.count == 1 && noiseSelection.contains($0.id) }
                                .map { .init(clip: $0.clip, name: "", contact: nil, enroll: false, noise: true, useSample: false) }
                            if !answers.isEmpty { submit() }
                        }
                    }
                } else if !completed, let first = visiblePrompts.first {
                    Button(String(localized: "Later")) { dismiss() }
                    Button(String(format: String(localized: "Start review (%lld)"), visiblePrompts.count)) { begin(first, all: true) }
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

    private var groupFilter: some View {
        Picker("", selection: Binding(get: { result.voiceGroups.isEmpty ? .insufficient : filter },
                                      set: { filter = $0 })) {
            if !result.voiceGroups.isEmpty {
                Text(String(format: String(localized: "Voice groups (%lld)"), result.voiceGroups.count))
                    .tag(nil as SpeakerRecognition.Prompt.Kind?)
            }
            ForEach(SpeakerRecognition.Prompt.Kind.allCases, id: \.self) { kind in
                let count = kind == .insufficient ? result.deferredGroups.count : result.voiceGroups.count { $0.kind == kind }
                let label = kind == .insufficient ? String(localized: "Other audio") : kind.title
                if count > 0 { Text("\(label) \(count)").tag(Optional(kind)) }
            }
        }.labelsHidden().disabled(!noiseSelection.isEmpty)
    }

    private var visiblePrompts: [SpeakerRecognition.Prompt] {
        if filter == .insufficient || result.voiceGroups.isEmpty { return result.deferredGroups }
        guard let filter else { return result.voiceGroups }
        return result.voiceGroups.filter { $0.kind == filter }
    }

    private func begin(_ first: SpeakerRecognition.Prompt, all: Bool) {
        session.stop()
        queue = all ? visiblePrompts : [first]
        batchCount = queue.count
    }

    @ViewBuilder private func review(_ item: SpeakerRecognition.Prompt) -> some View {
        HStack {
            Text(item.conflictingAudio ? String(localized: "Conflicting matches") : item.kind.title).font(.title2.bold())
            Spacer()
            Text("\(batchCount - queue.count + 1) / \(batchCount)").monospacedDigit().foregroundStyle(.secondary)
        }
        HStack {
            play(item.clip)
            Text(ClockText.time(item.clip.range.lowerBound)).monospacedDigit()
            Text(session.source.utterances.first { $0.id == item.id }?.text ?? "").lineLimit(3)
        }.padding().frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        if !item.candidates.isEmpty {
            VoiceCandidates(item: item, selected: .init(name, contact: contact)) { person in
                name = person.name
                contact = person.contact
            }
        } else {
            Text(item.headline).foregroundStyle(.secondary)
        }
        HStack {
            Menu(String(localized: "Choose name")) {
                ForEach(app.knownVoices.filter { result.scope.contacts?.contains($0.id) != false }) { person in
                    Button(person.displayName) { contact = person.id; name = person.name }
                }
                let choices = Set(result.scope.guests + Array(result.scope.local ?? []) + answers.filter { $0.contact == nil }.map(\.name))
                ForEach(choices.filter { !$0.isEmpty }.sorted(), id: \.self) { value in
                    Button(value) { contact = nil; name = value }
                }
            }.fixedSize()
            TextField(String(localized: "Other or new speaker"), text: Binding(get: { name }, set: { name = $0; contact = nil }))
                .textFieldStyle(.roundedBorder)
        }
        let collision = contact == nil && app.knownVoices.contains { $0.name == name.trimmed }
        if collision {
            Text(String(localized: "This name will stay separate from the same-named contact.")).foregroundStyle(.secondary)
        }
        if item.count > 1 {
            HStack {
                Toggle(String(format: String(localized: "Apply to all %lld similar turns"), item.count), isOn: $wholeGroup)
                Spacer()
                Button(String(localized: "Listen to group")) {
                    if session.playing != nil { session.stop() } else { session.play(item.clips, app: app) }
                }
            }
        }
        let sampleAllowed = item.canSample(.init(name.trimmed, contact: contact))
        if sampleAllowed {
            Toggle(String(localized: "Also add this excerpt to voice contacts"), isOn: $enroll).disabled(collision)
            Text(String(localized: "Only the displayed excerpt becomes a sample. Other turns are scored individually unless you select the group."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(String(localized: "This excerpt will not be used as a voice sample.")).foregroundStyle(.secondary)
        }
        Divider()
        HStack {
            Button(String(localized: "Mark as noise")) {
                answers.append(.init(clip: item.clip, name: "", contact: nil, enroll: false, noise: true, useSample: false,
                                     additional: wholeGroup ? Array(item.clips.dropFirst()) : []))
                advance()
            }
            Spacer()
            Button(String(localized: "Skip")) { advance() }
            Button(queue.count == 1 ? String(localized: "Confirm and save") : String(localized: "Confirm and continue")) {
                answers.append(.init(clip: item.clip, name: String(name.trimmed.prefix(120)), contact: contact,
                                     enroll: enroll && !collision && sampleAllowed, useSample: sampleAllowed,
                                     additional: wholeGroup ? Array(item.clips.dropFirst()) : []))
                advance()
            }.buttonStyle(.borderedProminent).disabled(name.trimmed.isEmpty)
        }
        HStack {
            Button(String(localized: "Discard and close")) { dismiss() }
            Spacer()
            if !answers.isEmpty {
                Button(String(format: String(localized: "Save %lld reviewed groups and finish"), answers.count)) { submit() }
            }
        }.buttonStyle(.link)
    }

    private func advance() {
        session.stop()
        name = ""
        contact = nil
        enroll = false
        wholeGroup = false
        queue.removeFirst()
        if queue.isEmpty, !answers.isEmpty { submit() }
    }

    private func submit() {
        session.stop()
        do {
            try app.submitAnswers(session.source, answers: answers)
            failedSave = false
            saving = true
        } catch { failedSave = true }
    }
}

extension SpeakerRecognition.Prompt.Kind {
    var title: String {
        switch self {
        case .one: String(localized: "One possible match")
        case .multiple: String(localized: "Multiple matches")
        case .newVoice: String(localized: "Possible new voice")
        case .insufficient: String(localized: "Insufficient audio")
        }
    }
}

extension SpeakerRecognition.Prompt {
    var headline: String {
        if conflictingAudio { return String(localized: "Original and enhanced audio disagree. Listen and choose a name.") }
        if suggestedNoise { return String(localized: "Possible background noise") }
        if kind == .insufficient { return String(localized: "Short, overlapping or unavailable audio") }
        if candidates.isEmpty { return String(localized: "No close reference. Listen to check for a new speaker.") }
        return candidates.map(\.person.displayName).joined(separator: " · ")
    }
}

struct VoiceCandidates: View {
    let item: SpeakerRecognition.Prompt
    let selected: SpeakerRecognition.Identity
    let choose: (SpeakerRecognition.Identity) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(localized: "AI candidates")).font(.headline)
                Spacer()
                Text(item.count > 1
                     ? String(localized: "Scored turns · mean primary / verifier")
                     : String(localized: "Similarity · primary / verifier")).font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(item.candidates) { candidate in
                        let active = selected.id == candidate.id
                        Button { choose(candidate.person) } label: {
                            HStack {
                                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(active ? Color.accentColor : .secondary)
                                Text(candidate.person.displayName).lineLimit(1).help(candidate.person.displayName)
                                Spacer()
                                if item.count > 1 {
                                    if item.unsupportedCandidates.contains(candidate.id) {
                                        Text(String(localized: "Weak on this clip")).font(.caption).foregroundStyle(.orange)
                                    }
                                    Text("\(candidate.evidenceCount)/\(item.count)").font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary).padding(.trailing, 8)
                                }
                                Text(verbatim: String(format: "%.2f  /  %.2f", candidate.primary, candidate.verifier))
                                    .monospacedDigit()
                            }.padding(.horizontal, 12).frame(height: 36)
                                .background(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.09),
                                            in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(height: CGFloat(item.candidates.count) * 42)
            Text(item.kind == .multiple
                 ? String(localized: "Several voices are similar. The scores are too close for an automatic match.")
                 : String(localized: "The similarity is below the automatic match threshold."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
