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
    @Environment(\.dismiss) private var dismiss
    @State private var sampling: Bool
    @State private var index = 0
    @State private var decisions: [UUID: VoiceAudit.Decision] = [:]
    @State private var problem: String?

    init(app: Workspace, session: VoiceAuditSession) {
        self.app = app
        self.session = session
        _sampling = State(initialValue: session.report.conflicts.isEmpty && !session.report.controls.isEmpty)
    }

    private var report: VoiceAudit { session.report }
    private var rows: [VoiceAudit.Comparison] { sampling ? report.controls : report.conflicts }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label(String(localized: "Review groups"), systemImage: "headphones").font(.title2.bold())
                Spacer()
                Text(String(format: String(localized: "%@ references · %@ of %@ candidates checked"),
                            report.references.formatted(), report.checked.formatted(), report.eligible.formatted()))
                    .foregroundStyle(.secondary)
            }
            Picker(String(localized: "Review groups"), selection: $sampling) {
                Text(String(format: String(localized: "Priority (%@)"), report.conflicts.count.formatted())).tag(false)
                Text(String(format: String(localized: "Spot checks (%@)"), report.controls.count.formatted())).tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if rows.indices.contains(index) {
                comparison(rows[index])
            } else {
                ContentUnavailableView {
                    Label(report.references < 2 ? String(localized: "Not enough clean examples") :
                          sampling ? String(localized: "No spot checks available") :
                          String(localized: "No strong disagreements"), systemImage: "waveform")
                } description: {
                    Text(String(localized: "Needs two named groups with clear solo examples. Brief or mixed speech is skipped. Unchecked turns may still be misgrouped."))
                }.frame(maxWidth: .infinity).frame(height: 220)
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
            } else if session.failed {
                Text(String(localized: "Couldn’t play this excerpt.")).foregroundStyle(.red)
            }
            if !decisions.isEmpty || !report.conflicts.isEmpty || !report.controls.isEmpty {
                Label(String(localized: "Saving rematches other turns locally. Undo restores both steps. Voice contacts stay unchanged."),
                      systemImage: "waveform").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 10) {
                if !rows.isEmpty {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel(String(localized: "Previous excerpt")).disabled(index == 0)
                    Text("\(index + 1) / \(rows.count)").monospacedDigit()
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel(String(localized: "Next excerpt")).disabled(index + 1 >= rows.count)
                }
                Spacer()
                Button(decisions.isEmpty ? String(localized: "Close") : String(localized: "Cancel")) {
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Button(String(format: String(localized: "Save & rematch (%@)"), decisions.count.formatted())) {
                    session.stop()
                    do {
                        try app.saveAudit(session, decisions: decisions)
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.borderedProminent).disabled(decisions.isEmpty || app.busy[session.source.id] != nil)
            }
        }
        .padding(22).frame(width: 648)
        .onChange(of: sampling) { session.stop(); index = 0 }
        .onChange(of: app.voiceAudit?.id) { if app.voiceAudit !== session { dismiss() } }
        .onDisappear { session.stop() }
    }

    private func move(_ step: Int) {
        guard rows.indices.contains(index + step) else { return }
        session.stop()
        index += step
    }

    @ViewBuilder private func comparison(_ row: VoiceAudit.Comparison) -> some View {
        Text(sampling ? String(localized: "The two models agree with the group. Listen to a random example.") :
             String(localized: "Both models favor C. Compare B with A and C before deciding."))
            .foregroundStyle(.secondary)
        HStack(spacing: 10) {
            clip(row.original, "A", String(localized: "Group example"))
            clip(row.sample, "B", String(localized: "Check this turn"), highlight: true)
            if let other = row.alternate { clip(other, "C", String(localized: "Possible match")) }
        }
        HStack {
            Button { session.play([row.original, row.sample], app: app) } label: {
                Label("A → B", systemImage: "play.fill")
            }
            if let other = row.alternate {
                Button { session.play([other, row.sample], app: app) } label: {
                    Label("C → B", systemImage: "play.fill")
                }
            }
            if session.playing != nil {
                Button(String(localized: "Stop")) { session.stop() }
            }
            Spacer()
            Text(String(localized: "Only an excerpt plays. Edits apply to the whole turn."))
                .font(.callout).foregroundStyle(.secondary)
        }
        let text = session.source.utterances.first(where: { $0.id == row.id })?.text ?? ""
        Text(text).lineLimit(3).frame(maxWidth: .infinity, minHeight: 46, alignment: .topLeading)
            .textSelection(.enabled).help(text)
        ViewThatFits(in: .horizontal) {
            reviewChoices(row.id, compact: false)
            reviewChoices(row.id, compact: true)
        }
        HStack {
            if let other = row.alternate {
                choice(.assignAlternate, String(format: String(localized: "Assign turn to %@ (C)"),
                                               session.source.label(other.speaker)), row.id)
            }
            Text(String(localized: "Flags keep the original label and exclude this turn from voice samples."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reviewChoices(_ id: UUID, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            choice(.keep, String(localized: "Same speaker"), id, compact: compact)
            ForEach([Utterance.VoiceIssue.different, .overlap, .exchange, .unclear], id: \.rawValue) { issue in
                choice(.flag(issue), issue.title, id, compact: compact)
            }
        }
    }

    private func choice(_ value: VoiceAudit.Decision, _ title: String, _ id: UUID, compact: Bool = false) -> some View {
        Toggle(isOn: Binding(get: { decisions[id] == value }, set: { decisions[id] = $0 ? value : nil })) {
            Text(title).lineLimit(1).truncationMode(.middle)
        }.toggleStyle(ReviewChoiceStyle(compact: compact)).help(title)
    }

    private func clip(_ clip: VoiceAudit.Clip, _ letter: String, _ title: String, highlight: Bool = false) -> some View {
        let active = session.playing == clip.id
        let name = session.source.label(clip.speaker)
        return Button {
            if active { session.stop() } else { session.play([clip], app: app) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(letter + " · " + title).font(.callout).foregroundStyle(.secondary)
                    Text(name).font(.headline).lineLimit(1)
                    Text(ClockText.time(clip.range.lowerBound)).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: active ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title).foregroundStyle(Color.accentColor)
            }.padding(12).frame(maxWidth: .infinity)
                .background(highlight || active ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(name)
    }
}

private struct ReviewChoiceStyle: ToggleStyle {
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let selected = configuration.isOn
        let dark = scheme == .dark
        let fill = dark ? Color(red: 0.22, green: 0.81, blue: 0.99) : Color(red: 0, green: 0.40, blue: 0.59)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: compact ? 3 : 5) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 15).accessibilityHidden(true)
                configuration.label.font((compact ? Font.caption : .callout).weight(.semibold))
            }
            .foregroundStyle(selected ? (dark ? Color.black : Color.white) : Color.primary)
            .padding(.horizontal, compact ? 5 : 9).frame(height: 30)
            .background(selected ? fill : Color.primary.opacity(0.07), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(selected ? 0 : 0.14)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
