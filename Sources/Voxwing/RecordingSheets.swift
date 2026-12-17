import FinchEngine
import SwiftUI

struct JoinSheet: View {
    let app: Workspace
    @State private var selected: Set<UUID>
    @State private var title: String
    @State private var fill = false
    @State private var process = true
    @State private var search = ""

    init(app: Workspace, ids: [UUID]) {
        self.app = app
        _selected = State(initialValue: Set(ids))
        let first = ids.compactMap(app.meeting).min { $0.startedAt < $1.startedAt }
        _title = State(initialValue: first?.title ?? "")
    }

    private var candidates: [Meeting] {
        let folded = app.foldedRecordings
        return app.meetings.filter {
            !$0.tracks.isEmpty && $0.duration > 0 && $0.state != .recording && app.busy[$0.id] == nil &&
                (selected.contains($0.id) || (!folded.contains($0.id) && !$0.archived)) &&
                (search.isEmpty || selected.contains($0.id) || $0.title.localizedStandardContains(search))
        }
    }

    var body: some View {
        let choices = candidates
        let ordered = choices.filter { selected.contains($0.id) }.sorted { $0.startedAt < $1.startedAt }
        let gaps = zip(ordered, ordered.dropFirst()).map { max(0, $1.startedAt.timeIntervalSince($0.recordingEnd)) }
        let gap = gaps.reduce(0, +)
        let length = ordered.reduce(0) { $0 + $1.duration } + (fill ? gap : 0)
        let job = RecordingWorkflow.mergePreview(ordered, settings: app.preferences)
        EditorSheet(title: String(localized: "Merge recordings"), icon: "rectangle.stack.badge.plus",
                    action: String(localized: "Merge"), enabled: ordered.count > 1 && title.nonEmpty != nil &&
                    (!fill || (gaps.max() ?? 0) <= 86_400), width: 570, commit: {
            app.joinRecordings(ordered, title: title, fill: fill, process: process, preview: job)
        }) {
            TextField(String(localized: "Meeting title"), text: $title).textFieldStyle(.roundedBorder).controlSize(.large)
            HStack {
                Text(String(localized: "In recording order")).font(.headline)
                Spacer()
                TextField(String(localized: "Search meetings"), text: $search).textFieldStyle(.roundedBorder).frame(width: 166)
            }
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(ordered + choices.filter { !selected.contains($0.id) }) { note in
                        candidate(note)
                    }
                }
            }.frame(height: min(204, CGFloat(max(2, choices.count)) * 56))
            if ordered.count > 1 {
                HStack {
                    Label(ClockText.time(length), systemImage: "waveform").monospacedDigit().font(.headline)
                    Spacer()
                    if gap > 0 {
                        Text(String(localized: "Gap") + "  " + ClockText.time(gap)).foregroundStyle(.secondary)
                        Picker(String(localized: "Gap"), selection: $fill) {
                            Text(String(localized: "Skip gap")).tag(false)
                            Text(String(localized: "Fill with silence")).tag(true)
                        }.labelsHidden().fixedSize()
                    }
                }
                if fill && (gaps.max() ?? 0) > 86_400 {
                    Hint(String(localized: "Choose Skip gap for interruptions longer than one day."))
                }
            }
            Toggle(String(localized: "Run workflow after merging"), isOn: $process)
            if process, let job {
                Hint(job.provider == .device ? job.settings.writer.title + " · " +
                     String(localized: "Reuse transcripts, transcribe missing parts and refresh the recap according to Workflow.")
                     : job.help)
            }
            preservationHint
        }
    }

    private func candidate(_ note: Meeting) -> some View {
        Toggle(isOn: Binding(get: { selected.contains(note.id) }, set: { value in
            if value { selected.insert(note.id) } else { selected.remove(note.id) }
        })) {
            HStack(spacing: 10) {
                SourceBadge(note: note, size: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(note.title).lineLimit(1).fontWeight(.medium)
                    Text(note.startedAt.formatted(date: .abbreviated, time: .shortened) + "  ·  " + note.shortDuration)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(note.utterances.isEmpty ? String(localized: "Audio only") :
                     (note.needsRecordingText ? String(localized: "Partial transcript") : String(localized: "Has transcript")))
                    .font(.caption).foregroundStyle(.secondary)
            }.contentShape(.rect)
        }.toggleStyle(.checkbox).padding(9)
            .background(selected.contains(note.id) ? Color.accentColor.opacity(0.11) : Color.secondary.opacity(0.06),
                        in: .rect(cornerRadius: 10))
    }
}

private var preservationHint: some View {
    Label(String(localized: "Original recordings and speaker labels stay available. Undo from More."),
          systemImage: "arrow.uturn.backward.circle").font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
}

struct SplitSheet: View {
    let app: Workspace
    let note: Meeting
    @State private var cut: Double
    @State private var first: String
    @State private var second: String
    @State private var recap: Bool
    @State private var discussion: Bool
    @State private var message = ""
    let suggestionTime: Double?

    init(app: Workspace, note: Meeting, time: Double?) {
        self.app = app
        self.note = note
        let suggested = note.splitSuggestion.flatMap { suggestion in
            note.utterances.first { $0.id == suggestion.line }?.start
        }
        suggestionTime = suggested
        let here = app.player.meetingID == note.id ? app.player.time : 0
        let point = time ?? suggested ?? (here > 0 && here < note.duration ? here : note.duration / 2)
        _cut = State(initialValue: min(note.duration - 0.1, max(0.1, point)))
        _first = State(initialValue: time == nil ? note.splitSuggestion?.first ?? note.title : note.title)
        _second = State(initialValue: (time == nil ? note.splitSuggestion?.second : nil) ?? String(localized: "After the meeting"))
        _recap = State(initialValue: app.preferences.workflow.file(for: note).summarize && !note.utterances.isEmpty)
        _discussion = State(initialValue: app.preferences.workflow.summarizeDiscussion && !note.utterances.isEmpty)
    }

    var body: some View {
        let suggestion = note.splitSuggestion
        let writer = app.splitWriter(note)
        EditorSheet(title: String(localized: "Split recording"), icon: "scissors",
                    action: String(localized: "Split"), enabled: first.nonEmpty != nil && second.nonEmpty != nil &&
                      app.busy[note.id] == nil, width: 584, commit: {
            app.splitRecording(note, at: cut, first: first, second: second, summarize: recap, discussion: discussion)
        }) {
            HStack {
                Label(note.title, systemImage: "waveform").font(.headline).lineLimit(1)
                Spacer()
                if app.busy[note.id] != nil { ProgressView().controlSize(.small) }
                Button(String(localized: "Find split with AI"), systemImage: "sparkles") {
                    message = ""
                    app.suggestSplit(note)
                }.disabled(note.utterances.isEmpty || writer == .extracts || app.busy[note.id] != nil)
            }
            if let suggestion, let suggestionTime {
                HStack(alignment: .top) {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                    Text(suggestion.reason).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(ClockText.time(suggestionTime)) { apply(suggestion, time: suggestionTime) }
                        .buttonStyle(.link).monospacedDigit()
                }.padding(11).background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: 10))
            } else if !message.isEmpty {
                Hint(message)
            } else if note.utterances.isEmpty {
                Hint(String(localized: "AI needs a transcript. You can split the audio manually."))
            } else if writer == .extracts {
                Hint(String(localized: "Select a writing model in Settings to find the split with AI."))
            } else {
                Hint(writer.title + " · " + String(localized: "AI uses transcript text only to find the end of the meeting."))
            }
            timeline
            VStack(spacing: 10) {
                part($first, Color.accentColor, cut, $recap)
                part($second, .teal, note.duration - cut, $discussion)
            }
            if recap || discussion {
                let service = RecordingWorkflow(note, settings: app.preferences).settings.writer
                Hint(String(localized: "Summary") + " · " + service.title)
            }
            preservationHint
        }
        .onChange(of: suggestion) { _, current in
            if let current, let suggestionTime { apply(current, time: suggestionTime) }
        }
        .onChange(of: app.busy[note.id]) { old, new in
            if old != nil && new == nil && suggestion == nil {
                message = String(localized: "No clear ending found. Pick a point manually.")
            }
        }
        .onDisappear { if app.player.meetingID == note.id { app.player.pause() } }
    }

    private func apply(_ suggestion: SplitSuggestion, time: Double) {
        cut = time
        first = suggestion.first
        second = suggestion.second
    }

    private func part(_ title: Binding<String>, _ color: Color, _ length: Double, _ enabled: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Capsule().fill(color).frame(width: 4, height: 26)
            TextField(String(localized: "Meeting title"), text: title).textFieldStyle(.roundedBorder)
            Text(ClockText.time(length)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Toggle(String(localized: "Summarize"), isOn: enabled).disabled(note.utterances.isEmpty)
        }
    }

    private var timeline: some View {
        VStack(spacing: 8) {
            HStack {
                Text("0:00")
                Spacer()
                Text(ClockText.time(cut)).font(.title3.weight(.semibold)).foregroundStyle(.primary)
                Spacer()
                Text(ClockText.time(note.duration))
            }.monospacedDigit().foregroundStyle(.secondary)
            GeometryReader { proxy in
                let position = proxy.size.width * cut / note.duration
                ZStack(alignment: .leading) {
                    Capsule().fill(.teal.opacity(0.65)).frame(height: 10)
                    Capsule().fill(Color.accentColor).frame(width: max(0, position), height: 10)
                    RoundedRectangle(cornerRadius: 4).fill(.primary).frame(width: 8, height: 29)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(.background, lineWidth: 2))
                        .offset(x: position - 4)
                }.contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        setCut((value.location.x / max(1, proxy.size.width) * note.duration).rounded())
                    }).accessibilityElement().accessibilityLabel(String(localized: "Split point"))
                    .accessibilityValue(ClockText.time(cut))
                    .accessibilityAdjustableAction { setCut(cut + ($0 == .increment ? 1 : -1)) }
            }.frame(height: 30)
            HStack {
                Button(String(localized: "Listen before"), systemImage: "play.fill") {
                    app.play(note, from: max(0, cut - 6), for: min(6, cut))
                }
                Spacer()
                Button("−1 s") { setCut(cut - 1) }
                Button("+1 s") { setCut(cut + 1) }
                Spacer()
                Button(String(localized: "Listen after"), systemImage: "play.fill") { app.play(note, from: cut, for: 6) }
            }
        }.padding(14).background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
    }

    private func setCut(_ value: Double) {
        cut = min(note.duration - 0.1, max(0.1, value))
    }
}
