import Foundation
import Synchronization
import Testing
@testable import FinchEngine

struct AutomaticTemplateTests {
    @Test func chooseOnceWithoutUploadingCustomNotes() async throws {
        let note = try TextImport.parse("Sam: Release next Friday.", title: "Test", extension: "txt")
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, audio in
            calls.withLock { $0 += 1 }
            #expect(audio == nil)
            #expect(rules.contains("Choose one template"))
            #expect(!rules.contains("private custom focus"))
            #expect(input.contains("Friday"))
            return #"{"template":"project REVIEW","overview":"Release next Friday.","items":[{"kind":"action","body":"Release","owner":"p1","line":1}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript, template: .automatic,
                                                                     custom: "private custom focus"))
        #expect(calls.withLock { $0 } == 1)
        #expect(result.automaticTemplate == NoteTemplate.project.rawValue)
        #expect(result.generatedBy == "fixture")
        #expect(result.items.first?.citation == note.utterances.first?.id)
        let stored = try JSONDecoder().decode(Recap.self, from: JSONEncoder().encode(result))
        #expect(stored.automaticTemplate == NoteTemplate.project.rawValue)
    }

    @Test func longMeetingsChooseAtSynthesisOnly() async throws {
        let content = String(repeating: "Sam: Standup now. Work on the release.\n", count: 260)
        let note = try TextImport.parse(content, title: "Test", extension: "txt")
        let calls = Mutex<[Bool]>([])
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture")) { rules, _, _ in
            let selecting = rules.contains("Choose one template")
            #expect(selecting == rules.contains("Combine all sections"))
            calls.withLock { $0.append(selecting) }
            return selecting ? #"{"template":"Stand-up","overview":"Release progress","items":[]}"#
                : #"{"template":"Interview","overview":"Standup about release","items":[]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .device, template: .automatic))
        let steps = calls.withLock { $0 }
        #expect(steps.count > 2 && steps.last == true && steps.dropLast().allSatisfy { !$0 })
        #expect(recap.automaticTemplate == NoteTemplate.standup.rawValue)
    }

    @Test func oversizedSynthesisStillChoosesAndKeepsOriginalEvidence() async throws {
        let content = String(repeating: "Sam: The team set a release date.\n", count: 270)
        let note = try TextImport.parse(content, title: "Test", extension: "txt")
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture")) { rules, input, _ in
            if rules.contains("Choose one template") {
                #expect(input.count <= 9_000 && input.contains("Section 1.") && input.contains("Section 2."))
                calls.withLock { $0 += 1 }
                return #"{"template":"Project review","overview":"Release planning","items":[]}"#
            }
            let long = String(repeating: "topic ", count: 1_300)
            return #"{"overview":"\#(long)","items":[{"kind":"action","body":"Ship","line":1}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .device, template: .automatic))
        #expect(calls.withLock { $0 } == 1)
        #expect(result.automaticTemplate == NoteTemplate.project.rawValue)
        #expect(result.items.contains { $0.citation == note.utterances.first?.id })
    }

    @Test func rejectInventedOrCustomNamesAndRespectManualChoices() async throws {
        let note = try TextImport.parse("Sam: Check the figures.", title: "Test", extension: "txt")
        for name in ["Custom", "Let the model choose", "Unknown", ""] {
            let recap = try RecapDecoder.decode(#"{"overview":"Keep this.","template":"\#(name)","items":[]}"#,
                                               meeting: note, permittedLines: [], model: "test", automatic: true)
            #expect(recap.automaticTemplate == nil && recap.overview == "Keep this.")
        }
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { rules, _, _ in
            #expect(rules.contains("Custom emphasis"))
            #expect(!rules.contains("Choose one template"))
            return #"{"overview":"Kept.","template":"Lecture","items":[]}"#
        }
        let fixed = try await engine.summarize(note, options: .init(mode: .transcript, template: .custom, custom: "Custom emphasis"))
        #expect(fixed.automaticTemplate == nil)
    }
}
