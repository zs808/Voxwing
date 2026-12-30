import Foundation
import Testing
@testable import FinchEngine

struct RecapEvidenceTests {
    @Test func listeningFlagsWithholdInheritedCodesButKeepEvidenceAndContext() async throws {
        var note = Meeting(title: "Audit", origin: .room)
        note.tracks = [.microphone]
        let host = note.addSpeaker(name: "Host")
        let inherited = note.addSpeaker(name: "Unreliable")
        note.utterances = [Utterance(speaker: host, start: 0, end: 3, text: "I will review it.", track: .microphone)]
        for issue in [Utterance.VoiceIssue.different, .overlap, .exchange, .unclear] {
            let start = Double(note.utterances.count * 4)
            var line = Utterance(speaker: inherited, start: start, end: start + 4,
                                 text: "I will follow up \(issue.rawValue)", track: .microphone)
            line.voiceIssue = issue
            note.utterances.append(line)
        }
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, _ in
            #expect(rules.contains("contextual evidence"))
            #expect(input.contains("1 p1 00:00") && !input.contains("p2"))
            #expect(input.contains("2 [different]") && input.contains("3 [overlap]"))
            #expect(input.contains("4 [exchange]") && input.contains("5 [unclear]"))
            return #"{"overview":"Audit","items":[{"kind":"action","body":"Follow up","line":4,"owner":"p1"},{"kind":"action","body":"Check","line":2,"owner":"p2"}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript))
        #expect(result.items.first?.citation == note.utterances[3].id)
        #expect(result.items.first?.owner == host)
        #expect(result.items.count == 2 && result.items.last?.owner == nil)
        #expect(!LocalExtract.recap(for: note).items.contains { $0.owner == inherited })
    }

    @Test func acknowledgementsAndUnclearAudioStayInSequenceForContext() async throws {
        var note = Meeting(title: "Context", origin: .room)
        note.tracks = [.microphone]
        let p = note.addSpeaker()
        for (i,text) in ["好，我来处理。","嗯，嗯。","[听不清]","嗯，嗯。"].enumerated() {
            let s = Double(i * 3)
            note.utterances.append(Utterance(speaker: p, start: s, end: s+3, text: text, track: .microphone))
        }
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, _ in
            #expect(input == "1 p1 00:00 好，我来处理。\n2 [short] 00:03 嗯，嗯。\n3 [short] 00:06 [听不清]\n4 [short] 00:09 嗯，嗯。")
            #expect(rules.contains("[听不清] as missing speech"))
            return #"{"overview":"Confirmed","items":[]}"#
        }
        _ = try await engine.summarize(note, options: .init(mode: .transcript))
    }

    @Test func shortTurnsReachTheModelWithoutTheirInheritedSpeaker() async throws {
        var note = Meeting(title: "Replies", origin: .room)
        note.tracks = [.microphone]
        let host = note.addSpeaker(name: "Host")
        let inherited = note.addSpeaker(name: "Wrong")
        note.utterances = [
            Utterance(speaker: host, start: 0, end: 2, text: "我发清单，行吗？", track: .microphone),
            Utterance(speaker: inherited, start: 2, end: 3, text: "可以。", track: .microphone),
            Utterance(speaker: inherited, start: 3, end: 4, text: "我来。", track: .microphone),
            Utterance(speaker: host, start: 4, end: 4.9, text: "我来复核。", track: .microphone)
        ]
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, _ in
            #expect(rules.contains("[short]") && rules.contains("surrounding question"))
            #expect(input.contains("1 p1 00:00") && input.contains("2 [short] 00:02 可以。"))
            #expect(input.contains("3 [short] 00:03 我来。") && !input.contains("p2"))
            #expect(input.contains("4 p1 00:04 我来复核。"))
            return #"{"overview":"Follow up","items":[{"kind":"action","body":"Send","line":2,"owner":"p1"},{"kind":"action","body":"Review","line":3,"owner":""}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .transcript))
        #expect(recap.items.map(\.owner) == [host, nil])
        #expect(recap.items.map(\.citation) == note.utterances[1...2].map(\.id))
        let local = LocalExtract.recap(for: note)
        #expect(local.items.first { $0.citation == note.utterances[2].id }?.owner == nil)
        #expect(local.items.first { $0.citation == note.utterances[3].id }?.owner == host)
        #expect(note.utterances[1].speaker == inherited)
    }

    @Test func aLongMixedTurnRetainsItsSpeakerAndCitationOnEachFragment() {
        let prefix = "17 p3 04:39 [mixed] "
        let body = String(repeating: "很长的一句发言", count: 3000)
        let rows = RecapText.Row(line: 17, prefix: prefix, body: body).audioRows(limit: 9000)
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.0 == 17 && $0.1.hasPrefix(prefix) && $0.1.count <= 9000 })
        #expect(rows.map { String($0.1.dropFirst(prefix.count)) }.joined() == body)
    }

    @Test func mixedTurnsKeepTheirContextAndTheModelsOwnerChoice() async throws {
        var note = Meeting(title: "Test", origin: .room)
        let host = note.addSpeaker(name: "Host")
        let mixed = note.addSpeaker(name: "Unreliable name")
        let noise = note.addSpeaker()
        note.speakers[1].isMixed = true
        note.speakers[2].isNoise = true
        note.utterances = [
            Utterance(speaker: host, start: 0, end: 1, text: "我来发清单。", track: .microphone),
            Utterance(speaker: noise, start: 1, end: 2, text: "背景杂音", track: .microphone),
            Utterance(speaker: mixed, start: 2, end: 4, text: "好，周五之前发。", track: .microphone),
            Utterance(speaker: mixed, start: 4, end: 6, text: "我来做复核。", track: .microphone)
        ]
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, audio in
            #expect(audio == nil && rules.contains("each marked turn independently"))
            #expect(!input.contains("Unreliable name") && !input.contains("背景杂音"))
            #expect(input == "1 p1 00:00 我来发清单。\n2 p2 00:02 [mixed] 好，周五之前发。\n3 p2 00:04 [mixed] 我来做复核。")
            return #"{"overview":"清单","items":[{"kind":"action","body":"发清单","owner":"p1","line":2},{"kind":"action","body":"复核","owner":"p2","line":3}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .transcript))
        #expect(recap.items.map(\.owner) == [host, mixed])
        #expect(recap.items.map(\.citation) == [note.utterances[2].id, note.utterances[3].id])
        #expect(LocalExtract.recap(for: note).items.contains { $0.citation == note.utterances[3].id })
    }

    @Test func mixedRulesReachSectionsAndFinalSynthesis() async throws {
        var note = Meeting(title: "Test", origin: .room)
        let group = note.addSpeaker()
        note.speakers[0].isMixed = true
        for i in 0..<180 {
            note.utterances.append(Utterance(speaker: group, start: Double(i), end: Double(i + 1),
                text: "The project needs review and another round of discussion.", track: .microphone))
        }
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture", contextWindow: 4096)) {
            rules, input, _ in
            #expect(rules.contains("each marked turn independently"))
            if rules.contains("Combine all sections") {
                #expect(rules.contains("Mixed group codes in this meeting: p1"))
                #expect(input.contains("[mixed] source=p1"))
                return #"{"overview":"Combined","items":[]}"#
            }
            #expect(input.contains("[mixed]") && rules.contains("one section"))
            return #"{"overview":"Details","items":[{"kind":"topic","body":"Review","line":1}]}"#
        }
        let result = try await engine.summarize(note, options: .init(mode: .device, template: .automatic))
        #expect(result.overview == "Combined")
    }

    @Test(arguments: NoteTemplate.allCases)
    func everyStyleUsesTheSameEvidenceRules(_ style: NoteTemplate) async throws {
        var note = Meeting(title: "Example", origin: .room)
        let owner = note.addSpeaker(name: "林一")
        let reviewer = note.addSpeaker(name: "陈晨")
        note.utterances = [
            Utterance(speaker: reviewer, start: 2, end: 3, text: "时间定在周五。", track: .microphone),
            Utterance(speaker: owner, start: 4, end: 8, text: "我会在周五前整理清单，发给陈晨复核。", track: .microphone)
        ]
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { rules, input, _ in
            #expect(rules.contains(style.focus))
            #expect(!rules.contains("[mixed]") && !input.contains("[mixed]"))
            #expect(!input.contains("林一") && !rules.contains("林一"))
            for phrase in ["decision:", "action:", "question:", "topic:", "risk:", "strongest supporting line",
                           "explicit deadline", "@[[pN]]", "later reversals"] {
                #expect(rules.contains(phrase))
            }
            return #"""
            {"overview":"[[p1]] 整理清单。","items":[
              {"kind":"decision","body":"确定在周五复核清单","line":1},
              {"kind":"action","body":"整理清单并发给 @[[陈晨]] 复核","owner":"[[p1]]","line":"2","due":"周五前"},
              {"kind":"question","body":"确认字段范围","line":1},
              {"kind":"topic","body":"清单内容","line":1},
              {"kind":"risk","body":"交付延迟的影响","line":2}
            ]}
            """#
        }
        let result = try await engine.summarize(note, options: .init(mode: .transcript, template: style))
        #expect(result.items.map(\.kind) == ItemKind.allCases)
        let task = try #require(result.items.first { $0.kind == .action })
        #expect(task.owner == owner && task.due == "周五前")
        #expect(note.citation(task)?.start == 4)
        #expect(task.body == "整理清单并发给 @[[p2]] 复核")
        note.rename(reviewer, to: "新姓名")
        #expect(note.render(task.body) == "整理清单并发给 @新姓名 复核")
    }

    @Test func ambiguousNamesAndMissingCodesCannotCreateLinks() throws {
        var note = Meeting(title: "Example", origin: .room)
        let sam = note.addSpeaker(name: "Sam")
        note.addSpeaker(name: "Sam")
        note.addSpeaker(name: "Not quoted")
        note.utterances = [Utterance(speaker: sam, start: 0, end: 1, text: "Sam", track: .microphone)]
        let result = try RecapDecoder.decode(#"""
        {"overview":"[[Sam]] [[Not quoted]] [[p2]]","items":[
          {"kind":"action","body":"Ask @[[Sam]]","owner":"Sam","line":2,"due":"?"},
          {"kind":"topic","body":"See [[p1]]","owner":"p2","line":1,"due":"Friday"}
        ]}
        """#, meeting: note, permittedLines: [1], model: "test")
        #expect(!result.overview.contains("[["))
        #expect(result.items[0].body == "Ask @Sam" && result.items[0].citation == nil)
        #expect(result.items[1].body == "See [[p1]]")
        #expect(result.items.allSatisfy { $0.owner == nil && $0.due.isEmpty })
    }

    @Test func synthesisCannotTurnReviewersOrUnrelatedOwnersIntoAssignees() throws {
        var note = Meeting(title: "Test", origin: .room)
        for name in ["One", "Two", "Three", "Four"] { note.addSpeaker(name: name) }
        let first = Utterance(speaker: "p1", start: 0, end: 1, text: "One", track: .microphone)
        let second = Utterance(speaker: "p3", start: 2, end: 3, text: "Two", track: .microphone)
        note.utterances = [first, second]
        let context = RecapDecoder.Synthesis(input: "Notify @[[p2]]. owner=p4 kind=action", items: [
            .init(kind: .action, body: "Notify @[[p2]]", owner: "p1", citation: first.id),
            .init(kind: .action, body: "Other", owner: "p3", citation: second.id)
        ])
        #expect(!context.codes.contains("p4"))
        let result = try RecapDecoder.decode(#"""
        {"overview":"Final","items":[
          {"kind":"action","body":"Notify @[[p2]]","owner":"p2","line":1},
          {"kind":"action","body":"Other","owner":"p3","line":1},
          {"kind":"action","body":"Other","owner":"p3","line":2}
        ]}
        """#, meeting: note, permittedLines: [1, 2], model: "fixture", synthesis: context)
        #expect(result.items.map(\.owner) == [nil, nil, "p3"])
        #expect(result.items.first?.body == "Notify @[[p2]]")
    }

    @Test func synthesisKeepsOwnerWhenSomeoneElseMakesTheAssignment() async throws {
        var note = Meeting(title: "Example", origin: .room)
        let one = note.addSpeaker()
        let two = note.addSpeaker()
        for i in 0..<250 {
            let speaker = i.isMultiple(of: 2) ? one : two
            let line = Utterance(speaker: speaker, start: Double(i), end: Double(i + 1),
                                 text: "The next release will need a review of all remaining work.", track: .microphone)
            note.utterances.append(line)
        }
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture", contextWindow: 4096)) {
            rules, input, _ in
            if rules.contains("Combine all sections") {
                #expect(input.contains("line=1 owner=p2 kind=action due=Friday"))
                #expect(input.contains("@[[p1]]"))
            } else if !input.hasPrefix("1 p1 ") { return #"{"overview":"Details","items":[]}"# }
            return #"{"overview":"Review","items":[{"kind":"action","body":"Send to @[[p1]]","owner":"p2","line":1,"due":"Friday"}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .device))
        #expect(recap.items.first?.owner == two && recap.items.first?.citation == note.utterances.first?.id)
        #expect(recap.items.first?.body == "Send to @[[p1]]")
    }

    @Test(arguments: [("林一", "林一平"), ("Ann", "Anna")])
    func shorterNameIsNotInferredFromLongerName(_ short: String, _ full: String) throws {
        var note = Meeting(title: "Test", origin: .room)
        let a = note.addSpeaker(name: short)
        let b = note.addSpeaker(name: full)
        note.utterances = [
            Utterance(speaker: a, start: 0, end: 1, text: "交给\(full)审核", track: .microphone),
            Utterance(speaker: b, start: 2, end: 3, text: "Thanks, \(short)", track: .microphone)
        ]
        let result = try RecapDecoder.decode(#"""
        {"overview":"Review","items":[
          {"kind":"action","body":"@[[\#(short)]]","owner":"\#(short)","line":1},
          {"kind":"action","body":"@[[\#(full)]]","owner":"\#(full)","line":1}
        ]}
        """#, meeting: note, permittedLines: [1, 2], model: "fixture")
        #expect(result.items[0].owner == nil && !result.items[0].body.contains("[["))
        #expect(result.items[1].owner == b && result.items[1].body == "@[[p2]]")
    }

    @Test func aLaterCancellationRemovesTheTaskEvenWithACustomFocus() async throws {
        let text = String(repeating: "Sam: Review the plan on Friday.\n", count: 350) + "Sam: Cancel the review."
        let note = try TextImport.parse(text, title: "Review", extension: "txt")
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture", contextWindow: 4096)) {
            rules, input, _ in
            if rules.contains("Combine all sections") { return #"{"overview":"Cancelled","items":[]}"# }
            if input.contains("Cancel the review.") { return #"{"overview":"Cancelled","items":[]}"# }
            return #"{"overview":"Review","items":[{"kind":"action","body":"Review on Friday","owner":"p1","line":1}]}"#
        }
        let recap = try await engine.summarize(note, options: .init(mode: .device, template: .custom, custom: "Track actions"))
        #expect(recap.overview == "Cancelled" && recap.items.isEmpty)
    }

    @Test func longFocusSurvivesOnSmallLocalModels() async throws {
        let focus = String(repeating: "项目", count: 600)
        let note = try TextImport.parse("Sam: Test", title: "Test", extension: "txt")
        let engine = NotebookIntelligence(config: .init(provider: .ollama, model: "fixture", contextWindow: 4096)) {
            rules, _, _ in
            #expect(rules.contains(focus) && rules.contains("decision, action, question, topic, risk"))
            return #"{"overview":"Test","items":[]}"#
        }
        _ = try await engine.summarize(note, options: .init(mode: .device, template: .custom, custom: focus))
    }
}
