import CryptoKit
import Foundation
import Observation
import Synchronization
import Testing
@testable import FinchEngine
@testable import Voxwing

@MainActor @Suite
struct RecordingRefreshTests {
    @Test func liveAutosavesRemainRecoverableAndSearchableWithoutReindexingEachTime() throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let vault = try NotebookVault(directory: path, key: SymmetricKey(size: .bits256))
        let app = Workspace(demo: false)
        app.vault = vault
        let index = try LibraryIndex()
        app.index = index
        var note = Meeting(title: "Test", origin: .call)
        note.state = .recording
        let speaker = note.addSpeaker()
        try #require(app.insert(note))
        app.change(note.id) {
            $0.utterances.append(Utterance(speaker: speaker, start: 0, end: 1, text: "会议检索", track: .system))
        }
        let recovered = try #require(vault.load().meetings.first)
        #expect(recovered.state == .interrupted)
        #expect(recovered.utterances.first?.text == "会议检索")
        #expect(try index.search("检索").isEmpty)
        app.query = "检索"
        #expect(app.visible.map(\.id) == [note.id])
        let invalidations = Mutex(0)
        withObservationTracking { _ = app.searchIndex("检索") } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        for i in 1...20 {
            app.change(note.id, delayed: true) { $0.notes = "Typing \(i)" }
            #expect(app.searchIndex("Typing") == [])
        }
        #expect(invalidations.withLock { $0 } == 0)
        #expect(app.persist(note.id))
        #expect(invalidations.withLock { $0 } == 1)
        #expect(app.searchIndex("Typing") == [note.id])
        app.change(note.id) { $0.notes = "Additional" }
        #expect(app.searchIndex("Additional") == [note.id])
        app.change(note.id) { $0.notes = "Final" }
        app.change(note.id) { $0.state = .ready }
        #expect(try index.search("Final") == [note.id])
        #expect(try index.search("Additional").isEmpty)
    }

    @Test func meterTicksOnlyInvalidateClockAcrossWholeSeconds() {
        let app = Workspace(demo: false)
        let live = LiveSession(id: UUID(), app: nil, microphone: true, room: false)
        let changes = Mutex(0)
        // Re-arm Observation after each change, like the clock in the toolbar.
        func observeClock() {
            withObservationTracking { _ = live.clockText } onChange: {
                changes.withLock { $0 += 1 }
            }
        }
        observeClock()
        for tick in 1...109 {
            let before = changes.withLock { $0 }
            let elapsed = Double(tick) / 10
            let level = Float(tick) / 200
            app.receive(.levels(elapsed: elapsed, microphone: level, system: level / 2), in: live)
            #expect(live.elapsed == elapsed)
            #expect(live.micLevel == level && live.callLevel == level / 2)
            #expect(live.clockText == ClockText.time(elapsed))
            if changes.withLock({ $0 }) != before { observeClock() }
        }
        #expect(changes.withLock { $0 } == 10)
        app.receive(.levels(elapsed: 3600.73, microphone: 0, system: 0), in: live)
        #expect(live.clockText == "1:00:00")
        #expect(live.elapsed == 3600.73)
    }

    @Test func repeatedCaptionsAndSilentMetersDoNotInvalidateViews() {
        let app = Workspace(demo: false)
        let live = LiveSession(id: UUID(), app: nil, microphone: true, room: false)
        let changed = Mutex(false)
        app.receive(.transcript(.init(source: .system, start: 0, end: 1, text: "Hello", isFinal: false)), in: live)
        withObservationTracking {
            _ = live.interim
            _ = live.micLevel
            _ = live.callLevel
        } onChange: {
            changed.withLock { $0 = true }
        }
        app.receive(.levels(elapsed: 2, microphone: 0, system: 0), in: live)
        app.receive(.transcript(.init(source: .system, start: 0, end: 2, text: "Hello", isFinal: false)), in: live)
        app.receive(.transcript(.init(source: .microphone, start: 0, end: 2, text: "", isFinal: true)), in: live)
        #expect(!changed.withLock { $0 })
        app.receive(.transcript(.init(source: .system, start: 0, end: 2, text: "", isFinal: true)), in: live)
        #expect(changed.withLock { $0 })
        #expect(live.interim.isEmpty)
    }

    @Test func recapCitationsKeepFirstMatchAndIgnoreMissingOrUnneededLines() {
        var meeting = Meeting(title: "Test", origin: .call)
        let first = Utterance(speaker: "p1", start: 0, end: 2, text: "First", track: .system)
        var duplicate = first
        duplicate.text = "Later"
        let last = Utterance(speaker: "p2", start: 3, end: 4, text: "Next", track: .microphone)
        meeting.utterances = [first, duplicate, last]
        let items = [
            RecapItem(kind: .decision, body: "A", citation: first.id),
            RecapItem(kind: .action, body: "B", citation: first.id),
            RecapItem(kind: .topic, body: "C", citation: UUID()),
            RecapItem(kind: .question, body: "D")
        ]
        let lines = meeting.citedLines(for: items)
        #expect(lines == [first.id: first])
        for item in items {
            #expect(item.citation.flatMap { lines[$0] } == meeting.citation(item))
        }
        #expect(meeting.citedLines(for: []).isEmpty)
    }
}
