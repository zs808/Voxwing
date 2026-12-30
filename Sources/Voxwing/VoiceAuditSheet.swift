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

struct VoiceAuditQueue {
    let rows: [VoiceAudit.Comparison]
    private(set) var index = 0
    private(set) var decisions: [UUID: VoiceAudit.Decision] = [:]

    init(_ report: VoiceAudit) {
        rows = report.conflicts + report.controls
    }

    var complete: Bool { !rows.isEmpty && decisions.count == rows.count }

    mutating func move(_ step: Int) {
        if rows.indices.contains(index + step) { index += step }
    }

    mutating func choose(_ decision: VoiceAudit.Decision, for id: UUID) {
        guard rows.indices.contains(index), rows[index].id == id,
              decision != .assignAlternate || rows[index].alternate != nil else { return }
        decisions[id] = decision
        if !complete {
            index = rows.indices.dropFirst(index + 1).first { decisions[rows[$0].id] == nil }
                ?? rows.indices.first { decisions[rows[$0].id] == nil } ?? index
        }
    }
}

struct VoiceAuditSheet: View {
    let app: Workspace
    let session: VoiceAuditSession
    @Environment(\.dismiss) private var dismiss
    @State private var queue: VoiceAuditQueue
    @State private var problem: String?

    init(app: Workspace, session: VoiceAuditSession) {
        self.app = app
        self.session = session
        _queue = State(initialValue: VoiceAuditQueue(session.report))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(String(localized: "Review groups"), systemImage: "headphones").font(.title2.bold())
                Spacer()
                if !queue.rows.isEmpty {
                    Text(String(format: String(localized: "Reviewed %@ of %@"),
                                queue.decisions.count.formatted(), queue.rows.count.formatted()))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if queue.rows.isEmpty {
                ContentUnavailableView {
                    Label(session.report.references < 2 ? String(localized: "Not enough clean examples") :
                          String(localized: "No strong disagreements"), systemImage: "waveform")
                } description: {
                    Text(String(localized: "Needs two named groups with clear solo examples. Brief or mixed speech is skipped. Unchecked turns may still be misgrouped."))
                }.frame(maxWidth: .infinity).frame(height: 220)
            } else {
                ProgressView(value: Double(queue.decisions.count), total: Double(queue.rows.count))
                comparison(queue.rows[queue.index])
                if let problem {
                    Text(problem).foregroundStyle(.red)
                } else if session.failed {
                    Text(String(localized: "Couldn’t play this excerpt.")).foregroundStyle(.red)
                }
                Divider()
                Label(queue.complete ? String(localized: "Review complete. Save to rematch locally. You can undo both steps together.") :
                       String(localized: "Choose to advance. Finish all excerpts before rematching this meeting."),
                      systemImage: queue.complete ? "checkmark.circle.fill" : "info.circle")
                    .font(.callout).foregroundStyle(queue.complete ? Color.accentColor : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if !queue.rows.isEmpty {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel(String(localized: "Previous excerpt")).disabled(queue.index == 0)
                    Text("\(queue.index + 1) / \(queue.rows.count)").monospacedDigit()
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel(String(localized: "Next excerpt")).disabled(queue.index + 1 >= queue.rows.count)
                }
                Spacer()
                Button(queue.decisions.isEmpty ? String(localized: "Close") : String(localized: "Cancel")) {
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                if !queue.rows.isEmpty {
                    Button(String(localized: "Save & rematch meeting")) {
                        guard queue.complete else { return }
                        session.stop()
                        do {
                            try app.saveAudit(session, decisions: queue.decisions)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).disabled(!queue.complete || app.busy[session.source.id] != nil)
                }
            }
        }
        .padding(22).frame(width: 648)
        .onChange(of: app.voiceAudit?.id) { if app.voiceAudit !== session { dismiss() } }
        .onDisappear { session.stop() }
    }

    private func move(_ step: Int) {
        session.stop()
        queue.move(step)
    }

    @ViewBuilder private func comparison(_ row: VoiceAudit.Comparison) -> some View {
        let text = session.source.utterances.first(where: { $0.id == row.id })?.text ?? ""
        let playing = session.playing != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                play(row.sample, title: String(localized: "Listen to this turn"))
                Spacer()
                Button {
                    if playing { session.stop() }
                    else { session.play([row.sample, row.original] + [row.alternate].compactMap { $0 }, app: app) }
                } label: {
                    Label(playing ? String(localized: "Stop") : String(localized: "Play turn then examples"),
                          systemImage: playing ? "stop.fill" : "play.fill")
                }
            }
            Text(text).lineLimit(3).frame(maxWidth: .infinity, minHeight: 52, alignment: .topLeading)
                .textSelection(.enabled).help(text)
        }.padding(14).background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        HStack {
            Text(String(localized: "Who said this?")).font(.title3.bold())
            Spacer()
            Text(String(localized: "Only an excerpt plays. Edits apply to the whole turn."))
                .font(.callout).foregroundStyle(.secondary)
        }
        HStack(spacing: 12) {
            person(row.original, row.id, original: true)
            if let other = row.alternate { person(other, row.id, original: false) }
        }
        HStack(spacing: 8) {
            choice(.flag(.different), row.alternate == nil ? String(localized: "Someone else") :
                   String(localized: "Neither speaker"), row.id)
            ForEach([Utterance.VoiceIssue.overlap, .exchange, .unclear], id: \.rawValue) { issue in
                choice(.flag(issue), issue.title, row.id)
            }
        }
        Text(String(localized: "Confirmed voices train this meeting only. Other choices flag the turn without assigning a new speaker."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func play(_ clip: VoiceAudit.Clip, title: String) -> some View {
        let active = session.playing == clip.id
        return Button {
            if active { session.stop() } else { session.play([clip], app: app) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: active ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title).foregroundStyle(Color.accentColor)
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(ClockText.time(clip.range.lowerBound)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(title)
    }

    private func person(_ clip: VoiceAudit.Clip, _ id: UUID, original: Bool) -> some View {
        let name = session.source.label(clip.speaker)
        return VStack(alignment: .leading, spacing: 9) {
            Text(original ? String(localized: "Current speaker") : String(localized: "Suggested speaker"))
                .font(.callout).foregroundStyle(.secondary)
            play(clip, title: name)
            choice(original ? .keep : .assignAlternate, String(format: String(localized: "Confirm %@"), name), id, wide: true)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }

    private func choice(_ value: VoiceAudit.Decision, _ title: String, _ id: UUID, wide: Bool = false) -> some View {
        let selected = queue.decisions[id] == value
        return Button {
            session.stop()
            queue.choose(value, for: id)
        } label: {
            Text(title).lineLimit(1).truncationMode(.middle)
        }.buttonStyle(ReviewChoiceStyle(selected: selected, wide: wide)).help(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ReviewChoiceStyle: ButtonStyle {
    let selected: Bool
    let wide: Bool
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        let fill = dark ? Color(red: 0.22, green: 0.81, blue: 0.99) : Color(red: 0, green: 0.40, blue: 0.59)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 5) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 15).accessibilityHidden(true)
            configuration.label.font(Font.callout.weight(.semibold))
        }
            .foregroundStyle(selected ? (dark ? Color.black : Color.white) : Color.primary)
            .padding(.horizontal, 10).frame(maxWidth: wide ? .infinity : nil).frame(height: 32)
            .background(selected ? fill : Color.primary.opacity(0.07), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(selected ? 0 : 0.14)))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
