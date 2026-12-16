import Foundation
import Testing
@testable import VoxwingKit

@Suite struct ContentTests {
    @Test func punctuationAloneDoesNotFloodTheLocalRecap() throws {
        let rows = (1...335).map { "问题\($0)？" } + ["我负责跟进。"]
        let note = try TextImport.parse(rows.joined(separator: "\n"), title: "Meeting", extension: "txt")
        let result = LocalExtract.recap(for: note)
        #expect(result.items.filter { $0.kind == .question }.count == 8)
        #expect(result.items.last?.kind == .action && note.utterances.count == 336)
    }

    @Test func localDecisionsNeedAnExplicitCommitmentAndDoNotRepeatInOverview() throws {
        let note = try TextImport.parse("这个参数决定显示范围。\n我们决定采用新方案。\n明天开始准备。", title: "会议", extension: "txt")
        let recap = LocalExtract.recap(for: note)
        #expect(recap.items.filter { $0.kind == .decision }.map(\.body) == ["我们决定采用新方案。"])
        #expect(!recap.overview.contains("我们决定采用新方案"))
    }

    @Test func localQuestionsUseOpenTasksAndSkipMatchesOnAuxiliaryWords() throws {
        var note = try TextImport.parse("Ari: I will test the build.\nBea: I will use a bicycle.\nAri: Who will monitor the weekend?", title: "Test", extension: "txt")
        note.recap = LocalExtract.recap(for: note)
        let task = try #require(note.recap.items.firstIndex { $0.body.contains("bicycle") })
        note.recap.items[task].done = true
        let next = LocalExtract.relatedLines(question: "Next steps", in: [note])
        #expect(next.map { $0.1.text } == ["I will test the build."])
        let match = LocalExtract.relatedLines(question: "Who will test the build?", in: [note])
        #expect(match.map { $0.1.text } == ["I will test the build."])
        let questions = LocalExtract.relatedLines(question: "Open questions", in: [note])
        #expect(questions.map { $0.1.text } == ["Who will monitor the weekend?"])
    }

    @Test func subtitleImportKeepsSpeakerIdentityAndTimes() throws {
        let vtt = """
        WEBVTT

        00:01.100 --> 00:05.400 align:start
        <v Ari>Does the preview work?</v>

        00:00:06.210 --> 00:00:09.250
        <v Bea>I'll test it on
        the second screen.</v>

        00:00:11.012 --> 00:00:14.500
        <v Ari>We agreed to test first.</v>
        """
        let note = try TextImport.parse(vtt, title: "Test", extension: "vtt")
        #expect(note.speakers.map(\.label) == ["Ari", "Bea"])
        #expect(note.utterances[1].text == "I'll test it on the second screen.")
        #expect(note.utterances[1].start == 6.21)
        #expect(note.duration == 14.5)
        let roundTrip = try TextImport.parse(note.export(.srt), title: "Again", extension: "srt")
        #expect(roundTrip.utterances.map(\.start) == note.utterances.map(\.start))
        #expect(roundTrip.speakers.map(\.name) == ["Ari", "Bea"])
    }

    @Test func badSubtitleIsNotPassedOffAsPlainText() {
        #expect(throws: (any Error).self) { try TextImport.parse("WEBVTT\n\nHi", title: "Empty", extension: "vtt") }
    }

    @Test func localExtractKeepsEvidenceAndOpenActions() throws {
        let note = try TextImport.parse("""
        Priya: We decided to use green.
        Anton: I'll publish the prototype on Friday.
        Jun: Who can test the map?
        """, title: "Sketch", extension: "txt")
        let recap = LocalExtract.recap(for: note)
        #expect(recap.items.contains(where: { $0.kind == .decision && $0.citation == note.utterances[0].id }))
        #expect(recap.items.first { $0.kind == .action }?.owner == note.speakers[1].id)
        #expect(recap.items.contains(where: { $0.kind == .question && $0.owner == nil }))
        #expect(!recap.overview.isEmpty)
    }

    @Test func searchIsAccentInsensitiveAndSafeForOperatorsAndRemoval() throws {
        let index = try LibraryIndex()
        var note = Meeting(title: "Café planning", origin: .note)
        note.notes = "Grève jeudi"
        try index.update(note)
        #expect(try index.search("cafe grev") == [note.id])
        #expect(try index.search("cafe OR \"missing") == [])
        note.notes = "Friday"
        try index.update(note)
        #expect(try index.search("grev").isEmpty)
        try index.delete(note.id)
        #expect(try index.search("Café").isEmpty)
    }
}
