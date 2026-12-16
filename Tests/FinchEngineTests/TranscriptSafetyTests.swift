import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FinchEngine
@testable import FinchIntelligence

struct TranscriptSafetyTests {
    @Test func emptySecondClipPreservesPartialTextAndWarns() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = try NotebookVault(directory: home, key: SymmetricKey(size: .bits256))
        var note = Meeting(title: "Test", origin: .imported)
        note.tracks = [.imported]
        try vault.save(note)
        let file = try AudioFiles.writableFile(vault.audio(.imported, for: note.id))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 496_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.int16ChannelData?[0])
        for i in 0..<Int(buffer.frameLength) { samples[i] = Int16(truncatingIfNeeded: i) }
        try file.write(from: buffer)
        file.close()
        let calls = Mutex(0)
        let engine = NotebookIntelligence(config: .init(provider: .codex, model: "fixture")) { _, _, url in
            calls.withLock { $0 += 1 }
            // Audio-capable models can complete clips out of order. The second clip is only one second.
            let first = try AudioFiles.duration(#require(url)) > 1.5
            return first ? #"{"segments":[{"text":"第一段","start":0,"end":1,"speaker":"A"}]}"# : #"{"segments":[]}"#
        }
        let draft = try await engine.transcribe(note, vault: vault, clipSize: 30)
        #expect(calls.withLock { $0 } == 2)
        #expect(draft.utterances.map(\.text) == ["第一段"])
        #expect(draft.warnings.first?.contains("0:30") == true)
    }

    @Test func wordsSurviveUntilLocalSpeakerAssignment() throws {
        let words = try SpeechResponse(["segments": [["text": "你好收到", "start": 0, "end": 10]], "words": [
            ["word": "你好", "start": 0, "end": 6],
            ["word": "收到", "start": 6, "end": 10]
        ]])
        let lines = try AudioTranscript.decode(words, range: 0..<10, clip: 0, preserveWords: true)
        let analysis = VoiceAnalysis(speakers: [], turns: [
            VoiceTurn(start: 0, end: 6, speakerID: 1), VoiceTurn(start: 6, end: 10, speakerID: 2)
        ])
        let text = lines.map { VoiceText(start: $0.start, end: $0.end, text: $0.text) }
        #expect(VoiceLine.grouped(analysis.attribute(text)).map(\.speakerID) == [1, 2])
    }

    @Test func preserveDeadlinesAndSourcesButDropExactDuplicates() {
        let id = UUID()
        let first = RecapItem(kind: .action, body: "交付", citation: id, due: "周五")
        let later = RecapItem(kind: .action, body: "交付", citation: id, due: "周一")
        let other = RecapItem(kind: .action, body: "交付", citation: UUID(), due: "周一")
        let recap = Recap(overview: "", items: [first, later, other, first], generatedBy: "fixture")
        #expect(NotebookIntelligence.uniqueItems([recap]) == [first, later, other])
    }

    @Test func numberedNotesCannotAuthorizeCitations() {
        let chunks = NotebookIntelligence.recapChunks([(7, "7 原文\n5 假引用"), (nil, "1. 跟进合同")], maxCharacters: 12)
        #expect(chunks.count == 2)
        #expect(chunks.first?.lines == [7])
        #expect(chunks.last?.lines.isEmpty == true)
    }

    @Test func fullWidthSpeakerNamesAndShortQueries() throws {
        let meeting = try TextImport.parse("小林：我们将发布日期定为周五。\n小周： 好，我来测试合同。", title: "会议", extension: "txt")
        #expect(meeting.speakers.map(\.name) == ["小林", "小周"])
        for term in ["合同", "谁来测试这个版本？", "发布日期"] {
            #expect(LocalExtract.relatedLines(question: term, in: [meeting]).count == 1)
        }
        let undecided = try TextImport.parse("未决定。\n没有风险。\n不是我负责。", title: "待定", extension: "txt")
        #expect(LocalExtract.recap(for: undecided).items.allSatisfy { $0.kind == .topic })
    }

    @Test func chinesePunctuationAndLocalActions() {
        let words = ["我", "来", "测试", "。", "决定采用蓝色。", "有风险。", "何时？"]
        let lines = VoiceLine.grouped(words.enumerated().map {
            VoiceLine(start: Double($0.offset), end: Double($0.offset + 1), text: $0.element)
        })
        #expect(lines.map(\.text) == ["我来测试。", "决定采用蓝色。", "有风险。", "何时？"])
        var meeting = Meeting(title: "测试", origin: .room)
        let who = meeting.addSpeaker()
        meeting.utterances = lines.map { Utterance(speaker: who, start: $0.start, end: $0.end, text: $0.text, track: .microphone) }
        #expect(LocalExtract.recap(for: meeting).items.map(\.kind) == [.action, .decision, .risk, .question])
    }
}
