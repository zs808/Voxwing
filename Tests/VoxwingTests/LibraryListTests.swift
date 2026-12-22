import AppKit
import FinchEngine
import SwiftUI
import Testing
@testable import Voxwing

@Suite(.serialized) @MainActor
struct LibraryListTests {
    // Testing a direct assignment to app.destination misses a broken List tag.
    @Test(arguments: [0, 236])
    func nextStepsIsSelectableWithAnyBadge(count: Int) async throws {
        _ = NSApplication.shared
        let app = Workspace(demo: true)
        var note = Meeting(title: "Review", origin: .imported)
        note.recap.items = (0..<count).map { RecapItem(kind: .action, body: "Task \($0)") }
        app.meetings = [note]
        let host = NSHostingView(rootView: LibrarySidebar(app: app))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 268, height: 790),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let sidebar = try #require(outline(in: host))
        let home = try #require(sidebar.selectedRowIndexes.first)
        let next = home + 1
        let row = try #require(sidebar.item(atRow: next))
        #expect(sidebar.delegate?.outlineView?(sidebar, shouldSelectItem: row) != false)
        sidebar.selectRowIndexes([next], byExtendingSelection: false)
        await Task.yield()
        #expect(app.destination == .tasks)
    }

    @Test func groupedTasksStayInLibraryOrderAndMatchTheBadge() throws {
        let app = Workspace(demo: true)
        var meetings = (0..<42).map { Meeting(title: "Review \($0)", origin: .imported) }
        for i in 0..<236 {
            meetings[i % 39].recap.items.append(RecapItem(kind: .action, body: "Task \(i)"))
        }
        meetings[39].recap.items = [RecapItem(kind: .decision, body: "Decision")]
        meetings[40].recap.items = [RecapItem(kind: .action, body: "Finished", done: true)]
        meetings[41].recap.items = [RecapItem(kind: .action, body: "Archived")]
        meetings[41].archived = true
        app.meetings = meetings
        let groups = FollowUpGroup.matching(app.meetings)
        #expect(groups.map(\.id) == meetings.prefix(39).map(\.id))
        #expect(groups.flatMap(\.items) == meetings.prefix(39).flatMap(\.recap.items))
        #expect(app.openActionCount == 236)
        let first = try #require(groups.first?.items.first)
        app.meetings[0].recap.items[0].done = true
        #expect(app.openActionCount == 235)
        let done = FollowUpGroup.matching(app.meetings, completed: true)
        #expect(done.flatMap(\.items).map(\.id) == [first.id, meetings[40].recap.items[0].id])
    }

    @Test(arguments: LibraryOrganization.Mode.allCases)
    func selectingAnotherMeetingClearsMeetingSpecificState(_ mode: LibraryOrganization.Mode) async throws {
        _ = NSApplication.shared
        let app = Workspace(demo: true)
        let short = Meeting(title: "Short", origin: .call)
        var long = Meeting(title: "Long", origin: .imported, startedAt: short.startedAt.addingTimeInterval(-3600))
        long.tracks = [.imported]
        app.meetings = [short, long]
        if mode != .date {
            let group = MeetingClassification(project: "Project", kind: .planning)
            app.organization.apply([short.id: group, long.id: group])
            app.organization.current.mode = mode
        }
        app.show(short.id, tab: .transcript)
        let host = NSHostingView(rootView: LibrarySidebar(app: app))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 268, height: 790),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let sidebar = try #require(outline(in: host))
        let first = try #require(sidebar.selectedRowIndexes.first)
        app.speakerGroup = .noise
        app.findText = "Short"
        app.revealLine = UUID()
        sidebar.selectRowIndexes([first + 1], byExtendingSelection: false)
        await Task.yield()
        #expect(app.selectedID == long.id && app.tab == .summary)
        #expect(app.findText.isEmpty && app.revealLine == nil && app.speakerGroup == .voices)
        #expect(NSImage(systemSymbolName: long.symbol, accessibilityDescription: nil) != nil)
        sidebar.selectRowIndexes([first], byExtendingSelection: false)
        await Task.yield()
        #expect(app.selectedID == short.id)
        app.organization.current.mode = .date
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        #expect(app.selectedID == short.id)
    }

    @Test func taskFiltersUseSpeakerNamesAndKeepCitations() {
        var note = Meeting(title: "Design", origin: .call)
        let me = note.addSpeaker(name: "Lee", isMe: true)
        let other = note.addSpeaker(name: "Chloé")
        let line = Utterance(speaker: me, start: 5, end: 9, text: "Send", track: .system)
        note.utterances = [line]
        let send = RecapItem(kind: .action, body: "Send to [[\(other)]]", owner: me, citation: line.id, due: "Friday")
        let plan = RecapItem(kind: .action, body: "Plan", owner: other)
        let free = RecapItem(kind: .action, body: "Unassigned")
        note.recap.items = [send, plan, free]
        for filter in [" Lee ", "send", "  friday", "chloe"] {
            #expect(FollowUpGroup.matching([note], mine: true, filter: filter).flatMap(\.items) == [send])
        }
        #expect(FollowUpGroup.matching([note], filter: "chloe").flatMap(\.items) == [send, plan])
        #expect(FollowUpGroup.matching([note], filter: "design").flatMap(\.items) == [send, plan, free])
        #expect(FollowUpGroup.matching([note], filter: "missing").isEmpty)
        #expect(note.citation(send) == line)
        #expect(note.citation(plan) == nil)
    }

    @Test func assignedToMeResolvesHistoricalOwnersWithoutChangingTheOriginal() throws {
        let contact = KnownVoice(name: "林青", vector: [1])
        let profile = try #require(PersonalVoice(id: contact.id, directory: [contact]))
        var note = Meeting(title: "Review", origin: .imported)
        let named = note.addSpeaker(name: contact.name)
        let voice = note.addSpeaker()
        note.speakers[1].suggestVoice(contact, similarity: 0.91)
        let guessed = note.addSpeaker()
        note.speakers[2].suggestedName = contact.name
        let line = Utterance(speaker: voice, start: 2, end: 5, text: "Plan", track: .imported)
        note.utterances = [line]
        let plan = RecapItem(kind: .action, body: "Plan", owner: voice, citation: line.id)
        let done = RecapItem(kind: .action, body: "Email", owner: named, done: true)
        note.recap.items = [plan, done, RecapItem(kind: .action, body: "Ask [[\(named)]]", owner: guessed),
                            RecapItem(kind: .action, body: contact.name, citation: line.id)]
        let history = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(note))
        #expect(FollowUpGroup.matching([history], mine: true).isEmpty)
        #expect(FollowUpGroup.matching([history], mine: true, profile: profile).flatMap(\.items) == [plan])
        #expect(FollowUpGroup.matching([history], mine: true, filter: "林", profile: profile).flatMap(\.items) == [plan])
        #expect(FollowUpGroup.matching([history], completed: true, mine: true, profile: profile).flatMap(\.items) == [done])
        #expect(history.citation(plan) == line)
        #expect(history == note)
        note.archived = true
        #expect(FollowUpGroup.matching([note], mine: true, profile: profile).isEmpty)
    }

    @Test func personalVoiceUsesIdentityBeforeNamesAndRejectsAmbiguousHints() throws {
        var me = KnownVoice(name: "Lee", vector: [1])
        me.department = "Design"
        let other = KnownVoice(name: "Lee", vector: [2])
        let unique = try #require(PersonalVoice(id: me.id, directory: [me]))
        let both = try #require(PersonalVoice(id: me.id, directory: [me, other]))
        var person = Speaker(id: "p1", name: "", color: 0)
        person.suggestVoice(me, similarity: nil)
        #expect(person.belongsToMe(both))
        person.suggestedVoiceID = other.id
        #expect(!person.belongsToMe(unique))
        person.suggestedVoiceID = nil
        #expect(person.belongsToMe(unique))
        #expect(!person.belongsToMe(both))
        person.name = " Lee "
        #expect(person.belongsToMe(unique))
        #expect(!person.belongsToMe(both))
        person.name = me.displayName
        #expect(person.belongsToMe(both))
        person.isNoise = true
        #expect(!person.belongsToMe(both))
        person.isMixed = true
        #expect(!person.belongsToMe(both))
        let mic = Speaker(id: "mic", name: "", color: 1, isMe: true)
        #expect(mic.belongsToMe(nil))
        #expect(mic.belongsToMe(both))
    }

    @Test func transcriptSearchCombinesWordsAndNamesWithSpeakerFilter() {
        var note = Meeting(title: "Review", origin: .imported)
        let lee = note.addSpeaker(name: "Lee")
        let zoe = note.addSpeaker(name: "Zoë")
        let first = Utterance(speaker: lee, start: 0, end: 1, text: "Hello Zoe", track: .imported)
        let second = Utterance(speaker: zoe, start: 1, end: 2, text: "Hi", track: .imported)
        let third = Utterance(speaker: lee, start: 2, end: 3, text: "Goodbye", track: .imported)
        note.utterances = [first, second, third]
        #expect(note.transcriptLines(matching: " ", speaker: nil) == note.utterances)
        #expect(note.transcriptLines(matching: " zoe ", speaker: nil) == [first, second])
        #expect(note.transcriptLines(matching: "zoe", speaker: lee) == [first])
        #expect(note.transcriptLines(matching: "", speaker: lee) == [first, third])
        note.rename(zoe, to: "Alice")
        #expect(note.transcriptLines(matching: "zoe", speaker: zoe).isEmpty)
    }

    private func outline(in view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        for child in view.subviews {
            if let result = outline(in: child) { return result }
        }
        return nil
    }
}
