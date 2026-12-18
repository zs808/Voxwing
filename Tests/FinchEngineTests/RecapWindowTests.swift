import Foundation
import Synchronization
import Testing
@testable import FinchEngine
import FinchIntelligence

struct RecapWindowTests {
    private func meeting(_ count: Int) -> Meeting {
        var note = Meeting(title: "Test", origin: .room)
        let speaker = note.addSpeaker()
        note.utterances = (0..<count).map { i in
            let start = Double(i * 3)
            return Utterance(speaker: speaker, start: start, end: start + 2,
                             text: "发言\(i) 我们接下来核对各个环节的处理方式，确认本周的计划和后续安排。", track: .microphone)
        }
        return note
    }

    @Test(arguments: [ModelProvider.codex, .openAI, .localCompatible])
    func twoHoursFitOneTextRequest(_ provider: ModelProvider) async throws {
        var note = meeting(2400)
        note.notes = "用户补充说明"
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: provider, model: "fixture", contextWindow: 272_000)) {
            instructions, input, audio in
            calls.withLock { $0 += 1 }
            #expect(audio == nil && input.count > 38_000)
            #expect(!instructions.contains("one section") && !instructions.contains("template"))
            #expect(input.contains("发言0 ") && input.contains("发言1199 ") && input.contains("发言2399 "))
            #expect(input.contains("用户补充说明"))
            return #"{"title":"计划","overview":"本周计划","items":[{"kind":"topic","body":"安排","line":2400}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript, includeNotes: true, generateTitle: true))
        #expect(calls.withLock { $0 } == 1)
        #expect(result.proposedTitle == "计划" && result.items.first?.citation == note.utterances.last?.id)
    }

    @Test func unadvertisedWindowTriesWholeInputAndOnlySplitsRejectedText() async throws {
        let note = meeting(1200)
        let calls = Mutex<[String]>([])
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { instructions, input, audio in
            #expect(audio == nil)
            let index = calls.withLock { $0.append(input); return $0.count }
            if index == 1 {
                #expect(input.count > 38_000 && input.contains("发言1199 "))
                throw ModelError.contextExceeded
            }
            if index == 3 { throw ModelError.http(413) }
            if instructions.contains("Combine all sections") {
                return #"{"overview":"Complete","items":[{"kind":"topic","body":"Done","line":1200}]}"#
            }
            #expect(!instructions.contains(#""title":"#))
            return #"{"overview":"Part","items":[{"kind":"topic","body":"Step","line":1200}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript, generateTitle: true))
        let inputs = calls.withLock { $0 }
        try #require(inputs.count >= 5)
        let accepted = inputs.enumerated().filter { $0.offset != 0 && $0.offset != 2 && $0.offset < inputs.count - 1 }
        #expect(accepted.map(\.element).joined(separator: "\n") == inputs[0])
        #expect(result.overview == "Complete" && result.items.first?.citation == note.utterances.last?.id)
    }

    @Test func smallerContextReservesRoomAndPreservesEvidenceDuringSynthesisFallback() async throws {
        let note = meeting(180)
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture", contextWindow: 4096)) {
            instructions, input, _ in
            calls.withLock { $0 += 1 }
            #expect(RecapText.tokens(input) + RecapText.tokens(instructions) < 4096)
            if instructions.contains("Combine all sections") { throw ModelError.contextExceeded }
            if instructions.contains("chronological section excerpts") {
                return #"{"overview":"Final","items":[]}"#
            }
            let detail = String(repeating: "核对项目进度。", count: 30)
            return #"{"overview":"\#(detail)","items":[{"kind":"action","body":"Review","line":1}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript))
        #expect(calls.withLock { $0 } >= 4)
        #expect(result.overview == "Final" && result.items.first?.citation == note.utterances.first?.id)
    }

    @Test(arguments: [ModelError.timedOut, .apiBalance, .http(429), .http(500), .incomplete, .refused])
    func unrelatedFailuresNeverReplay(_ failure: ModelError) async throws {
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .openAI, model: "fixture")) { _, _, _ in
            calls.withLock { $0 += 1 }
            throw failure
        }
        await #expect(throws: failure) {
            try await engine.summarize(meeting(60), options: .init(mode: .transcript))
        }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func longLinesRetainRealCitationsAndNotesCannotIntroduceThem() {
        let row = String(repeating: "1. 中文 🌱 Test ", count: 400)
        let chunks = RecapText.batches([.init(line: 31, prefix: "31 p2 00:45 ", body: row),
                                        .init(line: nil, prefix: "User notes:\n", body: String(repeating: "999. 用户备注", count: 240))],
                                       budget: 240)
        #expect(chunks.count > 2 && chunks.allSatisfy { RecapText.tokens($0.text) <= 240 })
        #expect(chunks.flatMap(\.rows).compactMap { $0.line == nil ? nil : $0.body }.joined() == row)
        #expect(chunks.allSatisfy { $0.text.hasPrefix($0.lines.isEmpty ? "User notes:\n" : "31 p2 00:45 ") })
        #expect(chunks.allSatisfy { $0.lines.isSubset(of: [31]) })
        #expect(chunks.last?.text.contains("999.") == true)
        let english = RecapText.Row(line: 1, prefix: "1 p1 00:00 ", body: String(repeating: "test ", count: 200))
        #expect(RecapText.batches([english], budget: 200).count == 2)
    }
}
