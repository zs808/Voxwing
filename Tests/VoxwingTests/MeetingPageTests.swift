import AppKit
import FinchEngine
import SwiftUI
import Testing
@testable import Voxwing

@Suite(.serialized) @MainActor
struct MeetingPageTests {
    private struct Detail: View {
        let app: Workspace

        var body: some View {
            if let note = app.selected {
                MeetingDetail(app: app, note: note)
            }
        }
    }

    private func meeting() -> Meeting {
        var note = Meeting(title: "Review", origin: .imported)
        let ids = (0..<116).map { _ in note.addSpeaker(name: "") }
        for index in 0..<400 {
            let time = Double(index * 3)
            note.utterances.append(Utterance(speaker: ids[index % ids.count], start: time, end: time + 2,
                                              text: "Discussion \(index)", track: .system))
        }
        note.recap.overview = "Overview"
        note.recap.items = (0..<60).map {
            RecapItem(kind: .action, body: "Task \($0)", citation: note.utterances[$0].id)
        }
        return note
    }

    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView, let document = scroll.documentView,
           scroll.frame.width > 300, document.frame.height > scroll.frame.height + 200 { return [scroll] }
        return view.subviews.flatMap { scrollViews($0) }
    }

    // Check lifetime and navigation rather than timing on a shared CI machine.
    @Test func longListsAreLazyAndStayWithinOneMeeting() async throws {
        _ = NSApplication.shared
        let app = Workspace(demo: true)
        var note = meeting()
        note.saveTranscriptRevision()
        note.rename(note.speakers[0].id, to: "New label")
        let other = meeting()
        let empty = Meeting(title: "Empty", origin: .imported)
        app.meetings = [note, other, empty]
        app.show(note.id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 720),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: Detail(app: app))
        window.contentView = host
        defer { window.contentView = nil }

        func settle(sourceLocation: SourceLocation = #_sourceLocation, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            let offsets = scrollViews(host).map { $0.contentView.bounds.minY }
            try #require(ready(), "Scroll offsets: \(offsets)", sourceLocation: sourceLocation)
        }

        try await settle { scrollViews(host).count == 1 }
        let summary = try #require(scrollViews(host).first)
        app.tab = .transcript
        try await settle { scrollViews(host).count == 2 }
        let transcript = try #require(scrollViews(host).first { $0 !== summary })
        app.tab = .notes
        try await settle { scrollViews(host).contains(summary) && scrollViews(host).contains(transcript) }
        app.goToLine(note.utterances[360], in: note)
        try await settle { app.revealLine == nil && transcript.contentView.bounds.minY > 5_000 }
        app.tab = .summary
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        app.tab = .transcript
        host.layoutSubtreeIfNeeded()
        #expect(scrollViews(host).contains(transcript))
        #expect(transcript.contentView.bounds.minY > 5_000)

        app.tab = .summary
        let version = app.transcriptVersion
        app.resetTranscriptView(for: other.id)
        #expect(app.transcriptVersion == version)
        app.restoreTranscript(note.id)
        #expect(app.transcriptVersion != version)
        try await settle { !scrollViews(host).contains(transcript) && scrollViews(host).count == 2 }
        let restored = try #require(scrollViews(host).first { $0 !== summary })
        #expect(restored.contentView.bounds.minY == 0)
        app.previews[note.id] = TranscriptPreview(call: false, names: [])
        try await settle { !scrollViews(host).contains(restored) }
        app.previews[note.id] = nil
        app.speakerGroup = .all
        app.findText = "first"
        app.revealLine = note.utterances[25].id
        let originalVersion = app.transcriptVersion
        app.show(other.id)
        try await settle { scrollViews(host).count == 1 && scrollViews(host).first === summary }
        #expect(app.speakerGroup == .voices && app.findText.isEmpty && app.revealLine == nil)
        #expect(app.transcriptVersion != originalVersion && app.tab == .summary)
        summary.contentView.scroll(to: NSPoint(x: 0, y: 550))
        summary.reflectScrolledClipView(summary.contentView)
        try await settle { summary.contentView.bounds.minY > 400 }
        app.show(note.id)
        try await settle { scrollViews(host).count == 1 && summary.contentView.bounds.minY < 30 }
        #expect(scrollViews(host).first === summary)
        app.show(empty.id)
        try await settle { scrollViews(host).isEmpty }
        #expect(app.revealLine == nil)
    }
}
