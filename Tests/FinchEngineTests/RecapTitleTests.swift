import Foundation
import Synchronization
import Testing
@testable import FinchEngine

struct RecapTitleTests {
    @Test(arguments: [true, false])
    func titleRespectsOptInAndStaysOutOfTheInput(enabled: Bool) async throws {
        var note = try TextImport.parse("Sam: Release on Friday.", title: "Private old title", extension: "txt")
        note.notes = "Private notes"
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, _ in
            calls.withLock { $0 += 1 }
            #expect(rules.contains(#""title":"#) == enabled)
            #expect(!input.contains("Private") && !rules.contains("Private"))
            return #"{"title":"  版本发布安排  ","template":"Project review","overview":"周五发布","items":[]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .transcript, template: .automatic,
                                                                    language: "中文", generateTitle: enabled))
        #expect(calls.withLock { $0 } == 1)
        #expect(recap.proposedTitle == (enabled ? "版本发布安排" : nil))
        #expect(recap.automaticTemplate == NoteTemplate.project.rawValue)
        #expect(recap.overview == "周五发布")
    }

    @Test(arguments: [NoteTemplate.automatic, .general])
    func onlyFinalSynthesisCanTitleAMultipartMeeting(style: NoteTemplate) async throws {
        let input = String(repeating: "Sam: The launch plan is ready for Friday.\n", count: 280)
        let note = try TextImport.parse(input, title: "Recording", extension: "txt")
        let calls = Mutex<[Bool]>([])
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture")) { rules, _, _ in
            let final = rules.contains("Combine all sections")
            #expect(rules.contains(#""title":"#) == final)
            calls.withLock { $0.append(final) }
            return final ? #"{"overview":"Final","title":"Launch plan","items":[]}"#
                         : #"{"overview":"First part","title":"Ignore this title","items":[]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .device, template: style, generateTitle: true))
        let events = calls.withLock { $0 }
        #expect(events.count > 2 && events.last == true && events.dropLast().allSatisfy { !$0 })
        #expect(recap.proposedTitle == "Launch plan")
    }

    @Test func notesDerivedTitleStaysOutOfLaterQuestionsWithoutNotes() async throws {
        var note = Meeting(title: "Recording", origin: .room)
        note.recap = Recap(overview: "Old")
        var recap = Recap(overview: "Private overview")
        recap.includesNotes = true
        recap.proposedTitle = "Private project"
        note.replaceRecap(recap, renamingTo: recap.proposedTitle)
        note.restoreRecap()
        note.restoreRecap()
        note.replaceRecap(Recap(overview: "Public overview"))
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { _, input, _ in
            #expect(!input.contains("Private") && input.contains("Public overview"))
            return "OK"
        }
        _ = try await engine.ask("What happened?", about: [note], mode: .transcript)
    }

    @Test func invalidTitleDoesNotDiscardGoodSummary() throws {
        let note = Meeting(title: "Original", origin: .imported)
        for title: Any in [false, NSNull(), "", "   ", String(repeating: "a", count: 81), "[[p1]]", "one\ntwo",
                           "<meeting topic>", "a\u{202e}txt", "……"] {
            let data = try JSONSerialization.data(withJSONObject: ["title": title, "overview": "Valid"])
            let recap = try RecapDecoder.decode(String(decoding: data, as: UTF8.self), meeting: note,
                                                permittedLines: [], model: "fixture", title: true)
            #expect(recap.proposedTitle == nil && recap.overview == "Valid")
        }
    }
}
