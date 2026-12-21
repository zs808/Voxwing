import Foundation
import Synchronization
import Testing
@testable import FinchEngine

struct LibraryOrganizerTests {
    @Test func bothDimensionsUseOnlyThePermittedTextAndAreMappedByID() async throws {
        var a = Meeting(title: "Project kickoff", origin: .call)
        a.recap.overview = "Rollout plan"
        a.notes = "Never share notes"
        a.tags = ["Private label"]
        a.utterances = [Utterance(speaker: a.addSpeaker(name: "Hidden name"), start: 0, end: 8,
                                  text: "Raw transcript", track: .microphone)]
        var b = Meeting(title: "Review", origin: .room)
        b.recap.overview = "Overview using private notes"
        b.recap.includesNotes = true
        let ids = [a.id.uuidString, b.id.uuidString]
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { rules, input, audio in
            #expect(audio == nil && rules.contains("project") && rules.contains("kind"))
            #expect(input.contains("Rollout plan") && input.contains("Review"))
            for omitted in ids + ["Raw transcript", "Hidden name", "Never share notes", "Private label", "Overview using private notes"] {
                #expect(!input.contains(omitted))
            }
            return #"""
            {"meetings":[{"id":2,"kind":"requirements","project":"Billing"},{"id":1,"project":"billing","kind":"planning"}]}
            """#
        }
        let result = try await engine.organizeLibrary([a,b])
        #expect(result[a.id] == .init(project: "billing", kind: .planning))
        #expect(result[b.id] == .init(project: "billing", kind: .requirements))
        var privateMeeting = a
        privateMeeting.localOnly = true
        await #expect(throws: IntelligenceFailure.privacy) { _ = try await engine.organizeLibrary([privateMeeting]) }
        b.recap.proposedTitle = "From notes"
        b.replaceRecap(b.recap, renamingTo: "From notes")
        #expect(!MeetingClassification.hasContent(b))
    }

    @Test func invalidOrPartialClassificationCannotBeApplied() {
        let one = #"{"id":1,"project":"A","kind":"sync"}"#
        for items in ["", one, one + "," + one, one + "," + one.replacingOccurrences(of: ":1", with: ":4"),
                      one + #",{"id":2,"project":"B","kind":"arbitrary"}"#] {
            #expect(throws: MeetingClassification.Failure.invalid) {
                _ = try MeetingClassification.decode("{\"meetings\":[\(items)]}", expecting: 1..<3)
            }
        }
    }

    @Test func smallerBatchesReuseNamesAndKeepGlobalIDsAfterAContextError() async throws {
        let records = (1...3).map { Meeting(title: "Meeting \($0)", origin: .call) }
        let count = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "test")) { _, input, _ in
            let n = count.withLock { $0 += 1; return $0 }
            if n == 1 { throw ModelError.contextExceeded }
            let row = n - 1
            #expect(input.contains("Meeting \(row)"))
            if row > 1 { #expect(input.contains("Inventory")) }
            return "{\"meetings\":[{\"id\":\(row),\"project\":\"Inventory\",\"kind\":\"sync\"}]}"
        }
        let result = try await engine.organizeLibrary(records)
        #expect(result.count == records.count && count.withLock { $0 } == 4)
    }

    @Test func noReplayAfterNetworkFailure() async {
        let count = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "test")) { _, _, _ in
            count.withLock { $0 += 1 }
            throw ModelError.timedOut
        }
        let notes = (0..<5).map { Meeting(title: "Entry \($0)", origin: .call) }
        await #expect(throws: ModelError.timedOut) { _ = try await engine.organizeLibrary(notes) }
        #expect(count.withLock { $0 } == 1)
    }

    @Test(arguments: ["Local excerpts", "本地摘录", "Edited", "已编辑"])
    func localQuotationsAreNotForwardedToCloud(_ name: String) async throws {
        var note = Meeting(title: "Planning", origin: .call)
        note.recap.generatedBy = name
        note.recap.overview = "Quoted transcript"
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "test")) { _, input, _ in
            #expect(!input.contains("Quoted transcript") && input.contains("Planning"))
            return #"{"meetings":[{"id":1,"project":"A","kind":"planning"}]}"#
        }
        _ = try await engine.organizeLibrary([note])
        note.defaultTitle = true
        #expect(!MeetingClassification.hasContent(note))
        #expect(MeetingClassification.hasContent(note, local: true))
    }
}
