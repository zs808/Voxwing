import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import FinchEngine

struct AutomaticTemplateTests {
    private static func checkFreeform(_ rules: String) {
        #expect(!rules.localizedCaseInsensitiveContains("template"))
        #expect(rules.contains(#""overview":"#) && rules.contains(#""items":"#))
        #expect(rules.contains("decision, action, question, topic, risk"))
        #expect(rules.contains("Decide what matters"))
        #expect(!rules.contains("remaining obstacle"))
        for style in NoteTemplate.allCases where style != .automatic {
            #expect(!rules.contains(style.focus))
        }
    }

    @Test func defaultIsFreeformWithoutUploadingCustomInstructions() async throws {
        let note = try TextImport.parse("Sam: Release next Friday.", title: "Test", extension: "txt")
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, audio in
            calls.withLock { $0 += 1 }
            #expect(audio == nil)
            Self.checkFreeform(rules)
            #expect(!rules.contains("private custom focus"))
            #expect(input.contains("Friday"))
            return #"{"template":"project REVIEW","overview":"Release next Friday.","items":[{"kind":"action","body":"Release","owner":"p1","line":1}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript, custom: "private custom focus"))
        #expect(calls.withLock { $0 } == 1)
        #expect(result.automaticTemplate == nil)
        #expect(result.generatedBy == "fixture")
        #expect(result.items.first?.citation == note.utterances.first?.id)
        var legacy = result
        legacy.automaticTemplate = NoteTemplate.project.rawValue
        let stored = try JSONDecoder().decode(Recap.self, from: JSONEncoder().encode(legacy))
        #expect(stored.automaticTemplate == NoteTemplate.project.rawValue)
    }

    @Test func longMeetingsUseFreeformThroughoutAndRespectAnEmptyFinalList() async throws {
        let content = String(repeating: "Sam: Standup now. Work on the release.\n", count: 260)
        let note = try TextImport.parse(content, title: "Test", extension: "txt")
        let calls = Mutex<[Bool]>([])
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture", contextWindow: 4096)) { rules, _, _ in
            Self.checkFreeform(rules)
            let final = rules.contains("Combine all sections")
            calls.withLock { $0.append(final) }
            return final ? #"{"overview":"The release question was resolved.","items":[]}"#
                : #"{"overview":"Release discussion","items":[{"kind":"question","body":"When?"}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .device, template: .automatic))
        let steps = calls.withLock { $0 }
        #expect(steps.count > 2 && steps.last == true && steps.dropLast().allSatisfy { !$0 })
        #expect(recap.automaticTemplate == nil && recap.items.isEmpty)
        #expect(recap.overview == "The release question was resolved.")
    }

    @Test func oversizedSynthesisKeepsOriginalEvidenceWithoutSelectingATemplate() async throws {
        let content = String(repeating: "Sam: The team set a release date.\n", count: 270)
        let note = try TextImport.parse(content, title: "Test", extension: "txt")
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture", contextWindow: 4096)) { rules, input, _ in
            Self.checkFreeform(rules)
            if rules.contains("chronological section excerpts") {
                #expect(input.count <= 9_000 && input.contains("Section 1.") && input.contains("Section 2."))
                calls.withLock { $0 += 1 }
                return #"{"template":"Project review","overview":"Release planning","items":[]}"#
            }
            let long = String(repeating: "topic ", count: 1_300)
            return #"{"overview":"\#(long)","items":[{"kind":"action","body":"Ship","line":1}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .device, template: .automatic))
        #expect(calls.withLock { $0 } == 1)
        #expect(result.automaticTemplate == nil && result.overview == "Release planning")
        #expect(result.items.contains { $0.citation == note.utterances.first?.id })
    }

    @Test func multipartAudioUsesTheSameFreeformContract() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AudioFiles.writableFile(url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 496_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.int16ChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength))
        try file.write(from: buffer)
        file.close()
        let calls = Mutex<[Bool]>([])
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { rules, _, audio in
            Self.checkFreeform(rules)
            calls.withLock { $0.append(audio != nil) }
            return #"{"overview":"Overview","items":[]}"#
        }
        let note = Meeting(title: "Test", origin: .room)
        _ = try await engine.summarize(note, options: .init(mode: .audio, clipSize: 30), audio: [url])
        #expect(calls.withLock { $0 } == [true,true,false])
    }

    @Test func ignoreUnsolicitedTemplateNamesAndRespectManualChoices() async throws {
        let note = try TextImport.parse("Sam: Check the figures.", title: "Test", extension: "txt")
        for name in ["Custom", "Let the model choose", "Unknown", ""] {
            let recap = try RecapDecoder.decode(#"{"overview":"Keep this.","template":"\#(name)","items":[]}"#,
                                               meeting: note, permittedLines: [], model: "test")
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

    @Test(arguments: NoteTemplate.allCases.filter { $0 != .automatic && $0 != .custom })
    func explicitStylesKeepTheirFocus(_ style: NoteTemplate) async throws {
        let note = try TextImport.parse("Sam: Hello.", title: "Test", extension: "txt")
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, _, _ in
            #expect(rules.contains(style.focus))
            #expect(!rules.contains(NoteTemplate.automatic.focus))
            #expect(!rules.contains("private instructions"))
            return #"{"overview":"Notes","items":[]}"#
        }
        _ = try await engine.summarize(note, options: .init(mode: .transcript, template: style, custom: "private instructions"))
    }
}
