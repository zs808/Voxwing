import CryptoKit
import FinchEngine
import Foundation
import Testing
@testable import Voxwing

@MainActor @Suite
struct TranscriptImportTests {
    private let sample = """
    小林
    10:32:26
    我们决定：先核对进度。
    这里是第二行。

    小周
    10:32:44
    计划在 12:30 前发出。

    小林
    11:36:42
    好的。
    """

    @Test func wallClockTranscriptPreservesNamesTimesAndBody() async throws {
        let note = try await TranscriptInput.pasted(sample).preview()
        #expect(note.tracks.isEmpty && note.origin == .imported && note.state == .ready)
        #expect(note.speakers.map(\.name) == ["小林", "小周"])
        #expect(note.utterances.map(\.speaker) == ["p1", "p2", "p1"])
        #expect(note.utterances.map(\.start) == [0, 18, 3856])
        #expect(note.utterances.first?.text == "我们决定：先核对进度。\n这里是第二行。")
        #expect(note.duration == 3856)
        #expect(note.transcriptTime(18) == "10:32:44")
        #expect(note.export(.srt).contains("00:00:18,000"))
        let again = try TextImport.parse(note.export(.text), title: "Again", extension: "txt")
        #expect(again.utterances.map(\.text) == note.utterances.map(\.text))
        #expect(again.export(.text) == note.export(.text))
    }

    @Test func clockTurnsHandleMidnightSameSecondAndWindowsNewlines() throws {
        let text = "\u{FEFF}Pat Lee 23:59:55\r\nFirst\r\n\r\nSam\r\n00:00:02\r\nSecond\r\nPat Lee 00:00:02\r\nThird"
        let note = try TranscriptInput.pasted(text).parse()
        #expect(note.utterances.map(\.start) == [0, 7, 7])
        #expect(note.utterances.map(\.text) == ["First", "Second", "Third"])
        #expect(note.speakers.map(\.name) == ["Pat Lee", "Sam"])
        #expect(note.transcriptTime(7) == "00:00:02")
    }

    @Test func brokenClockTurnsDoNotCreatePartialMeetings() {
        for input in ["Pat\n10:32:26\nFirst\nLee\n10:32:44", "Pat\n25:10:22\nText",
                      "Pat\n10:32:44\nOne\nLee\n10:30:01\nTwo", "Pat\n10:32:26\nLee\n10:33:00\nText"] {
            #expect(throws: TextImport.Failure.self) { try TranscriptInput.pasted(input).parse() }
        }
    }

    @Test func clockTimesInSpeechDoNotBecomeNewSpeakers() throws {
        let input = "小林\n  \n10:32:26\n今天的截止时间是 12:30:00\n小周\n10:33:00\n收到\n提交时间是 12:00:00\n请准时。"
        let note = try TranscriptInput.pasted(input).parse()
        #expect(note.speakers.map(\.name) == ["小林", "小周"])
        #expect(note.utterances.map(\.text) == ["今天的截止时间是 12:30:00", "收到\n提交时间是 12:00:00\n请准时。"])
    }

    @Test func plainTextAndPastedSubtitlesStayRelative() throws {
        let plain = try TranscriptInput.pasted("[00:10] 小林：明天发布。\n[01:00] Sam: Confirmed.").parse()
        #expect(plain.transcriptClockStart == nil && plain.utterances.map(\.start) == [10, 60])
        let srt = try TranscriptInput.pasted("1\n00:00:02,250 --> 00:00:03,100\nSam: Ready").parse()
        #expect(srt.utterances.count == 1 && srt.utterances.first?.start == 2.25)
        #expect(srt.speakers.first?.name == "Sam")
        #expect(srt.transcriptClockStart == nil)
        let wholeSeconds = try TranscriptInput.pasted("1\n00:00:02 --> 00:00:04\nSam: Ready").parse()
        #expect(wholeSeconds.utterances.count == 1 && wholeSeconds.duration == 4)
    }

    @Test func fileAndPasteSaveWithoutAudioOrProviderRequests() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let vault = try NotebookVault(directory: root, key: SymmetricKey(size: .bits256))
        let app = Workspace(demo: false)
        defer { app.shutdown(); try? FileManager.default.removeItem(at: root) }
        app.vault = vault
        app.index = try LibraryIndex()
        app.sessionGate = SessionGate(consoleReady: { true })
        app.preferences.writer = .openAI
        app.preferences.workflow.imported.engine = .codex
        app.preferences.workflow.imported.transcribe = .always
        app.hasBooted = true
        let url = root.appending(path: "Plan.TXT")
        try sample.write(to: url, atomically: true, encoding: .utf8)
        let note = try await TranscriptInput.file(url).preview()
        let day = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 12)))
        #expect(app.saveTranscript(note, title: "Plan review", date: day, summarizeOnImport: false))
        let saved = try #require(app.selected)
        #expect(saved.title == "Plan review" && saved.defaultTitle == false)
        #expect(Calendar.current.isDate(saved.startedAt, inSameDayAs: day))
        #expect(Calendar.current.component(.hour, from: saved.startedAt) == 10)
        #expect(saved.recap.isEmpty && app.tab == .transcript)
        #expect(app.jobs.isEmpty && app.previews.isEmpty && app.session == nil)
        #expect(try vault.load().meetings.first?.transcriptTime(18) == "10:32:44")
        app.query = "进度"
        #expect(app.visible.map(\.id) == [saved.id])
        app.query = "进核"
        #expect(app.visible.isEmpty)
        app.query = "小周 review"
        #expect(app.visible.map(\.id) == [saved.id])
        app.query = ""
        app.preferences.workflow.imported.summarize = true
        app.importURLs([url])
        let automatic = try #require(app.selected)
        #expect(automatic.id != saved.id && automatic.title == "Plan" && automatic.defaultTitle == true)
        #expect(automatic.tracks.isEmpty && automatic.utterances.count == 3)
        #expect(!automatic.recap.isEmpty && app.jobs.isEmpty && app.sheet == nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == sample)
    }
}
