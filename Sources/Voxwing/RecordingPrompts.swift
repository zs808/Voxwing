import FinchEngine
import SwiftUI

struct RecordingMenu: View {
    let app: Workspace
    let note: Meeting

    var body: some View {
        Menu(String(localized: "Recording edits"), systemImage: "scissors") {
            if note.state == .interrupted && note.origin != .imported {
                Button(String(localized: "Continue this meeting"), systemImage: "record.circle") {
                    app.offerContinuation(note)
                }.disabled(app.session != nil)
            }
            Button(String(localized: "Merge recordings"), systemImage: "rectangle.stack.badge.plus") {
                app.sheet = .joinRecordings([note.id])
            }
            Button(String(localized: "Split recording"), systemImage: "scissors") {
                app.player.pause()
                app.sheet = .splitRecording(note.id, nil)
            }.disabled(note.duration <= 0.2)
            if let edit = note.recordingEdit {
                Divider()
                Menu(String(localized: "Original recordings")) {
                    ForEach(edit.parents.compactMap(app.meeting)) { source in
                        Button(source.title) { app.show(source.id) }
                    }
                }
                if !edit.undone {
                    Button(String(localized: "Undo recording edit"), systemImage: "arrow.uturn.backward") {
                        app.undoRecordingEdit(note)
                    }
                }
            }
        }
    }
}

struct ResumeBanner: View {
    let app: Workspace
    let note: Meeting
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "Recording interrupted")).font(.headline)
                Text(note.title + " · " + note.shortDuration).lineLimit(1).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(String(localized: "New recording")) { app.setupRecording() }
            Button(String(localized: "Continue this meeting")) { app.offerContinuation(note) }
                .buttonStyle(.borderedProminent)
        }.padding(12).background(.orange.opacity(0.08), in: .rect(cornerRadius: 12))
    }
}

struct RecordingPrompts: View {
    let app: Workspace
    let note: Meeting

    var body: some View {
        if let interrupted = app.recentInterruption, note.id == interrupted.id {
            ResumeBanner(app: app, note: note).padding(.bottom, 12)
        } else if let suggestion = note.splitSuggestion,
                  let line = note.utterances.first(where: { $0.id == suggestion.line }) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
                Text(ClockText.time(line.start)).monospacedDigit()
                Text(suggestion.reason).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "Review split")) { app.sheet = .splitRecording(note.id, nil) }
                Button(String(localized: "Dismiss"), systemImage: "xmark") {
                    app.change(note.id) { $0.splitSuggestion = nil }
                }.buttonStyle(.plain).labelStyle(.iconOnly)
            }.padding(10).background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: 10)).padding(.bottom, 12)
        } else if let edit = note.recordingEdit, !edit.undone {
            HStack {
                Label(edit.parents.count > 1 ? String(localized: "Merged recording") : String(localized: "Split recording"),
                      systemImage: edit.parents.count > 1 ? "rectangle.stack" : "scissors")
                if edit.pieces.contains(where: { $0.gap > 0 }) {
                    Menu(String(localized: "Interruptions")) {
                        ForEach(edit.pieces.indices, id: \.self) { i in
                            let piece = edit.pieces[i]
                            if piece.gap > 0 {
                                Button(ClockText.time(piece.start) + " · " + String(localized: "Gap") + " " + ClockText.time(piece.gap)) {
                                    app.play(note, from: piece.start)
                                }
                            }
                        }
                    }.fixedSize()
                }
                Spacer()
                Button(String(localized: "Undo recording edit")) { app.undoRecordingEdit(note) }.buttonStyle(.link)
            }.font(.callout).foregroundStyle(.secondary).padding(.bottom, 10)
        } else if let previous = app.recentInterruption, note.state == .ready, !note.tracks.isEmpty,
                  note.origin == previous.origin, note.startedAt > previous.startedAt,
                  note.startedAt.timeIntervalSince(previous.startedAt) - previous.duration < 1800 {
            HStack {
                Label(String(localized: "An earlier recording was interrupted."), systemImage: "waveform")
                Spacer()
                Button(String(localized: "Merge recordings")) { app.sheet = .joinRecordings([previous.id, note.id]) }
            }.padding(.bottom, 12)
        }
    }
}
