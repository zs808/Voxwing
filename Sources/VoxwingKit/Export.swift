import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case markdown = "md", text = "txt", srt, vtt, json
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .markdown: String(localized: "Meeting notes (Markdown)")
        case .text: String(localized: "Transcript (plain text)")
        case .srt: String(localized: "Subtitles (SRT)")
        case .vtt: String(localized: "Subtitles (WebVTT)")
        case .json: String(localized: "Meeting data (JSON)")
        }
    }
}

extension Meeting {
    public var summaryText: String {
        var sections: [String] = []
        if !recap.overview.isEmpty { sections.append(render(recap.overview)) }
        for kind in ItemKind.allCases {
            let rows = recap.items.filter { $0.kind == kind }.map { item in
                var line = "- "
                if kind == .action { line += item.done ? "[x] " : "[ ] " }
                if let id = item.owner { line += "\(label(id)) - " }
                line += render(item.body)
                if !item.due.isEmpty { line += " (\(item.due))" }
                if let source = citation(item) { line += " [\(transcriptTime(source.start))]" }
                return line
            }
            if !rows.isEmpty { sections.append("## \(kind.title)\n\n" + rows.joined(separator: "\n")) }
        }
        return sections.joined(separator: "\n\n")
    }

    public func export(_ format: ExportFormat) -> String {
        switch format {
        case .markdown:
            var sections = ["# " + title, [startedAt.formatted(), appName, ClockText.time(duration)]
                .filter { !$0.isEmpty }.joined(separator: " · ")]
            if !recap.isEmpty { sections.append(summaryText) }
            if !notes.isEmpty { sections.append(String(localized: "## Notes\n\n") + notes) }
            if !bookmarks.isEmpty {
                sections.append(String(localized: "## Bookmarks\n\n") + bookmarks.map {
                    "- [\(transcriptTime($0.time))] \($0.text)"
                }.joined(separator: "\n"))
            }
            if !utterances.isEmpty { sections.append(String(localized: "## Transcript\n\n") + export(.text)) }
            return sections.joined(separator: "\n\n") + "\n"
        case .text:
            if transcriptClockStart != nil {
                return utterances.map { "\(label($0.speaker))\n\(transcriptTime($0.start))\n\($0.text)" }.joined(separator: "\n")
            }
            let shorts = shortTurnIDs
            return utterances.map { "[\(ClockText.time($0.start))] \(turnLabel($0, shorts: shorts)): \($0.text)" }
                .joined(separator: "\n")
        case .srt, .vtt:
            let web = format == .vtt
            let shorts = shortTurnIDs
            let rows = utterances.enumerated().map { index, line -> String in
                let from = ClockText.subtitle(line.start, web: web)
                let to = ClockText.subtitle(max(line.start + 0.1, line.end), web: web)
                let caption = "\(turnLabel(line, shorts: shorts)): \(line.text)".split(whereSeparator: \.isNewline).joined(separator: " ")
                    .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                return "\(index + 1)\n\(from) --> \(to)\n\(caption)\n"
            }
            return (web ? "WEBVTT\n\n" : "") + rows.joined(separator: "\n")
        case .json:
            var copy = self
            copy.shareWithAgents = false
            copy.removeHistoryForExport()
            copy.invitees = []
            copy.voiceContactIDs = nil
            copy.audioImportedAt = nil
            copy.voiceChecks = nil
            copy.confirmedVoiceExamples = nil
            let shorts = shortTurnIDs
            for i in copy.utterances.indices {
                let line = utterances[i]
                copy.utterances[i].reviewedSpeaker = nil
                copy.utterances[i].voiceReference = nil
                if shorts.contains(line.id) {
                    copy.utterances[i].shortAttribution = .unassigned
                } else if line.isShortTurnCandidate && (line.reviewedSpeaker == line.speaker ||
                    confirmedVoiceExamples?.contains(line.id) == true || meetingVoiceSamples?.contains(line.id) == true) {
                    copy.utterances[i].shortAttribution = .verified
                }
            }
            copy.calendarTitle = nil
            copy.warnings = []
            for index in copy.speakers.indices {
                copy.speakers[index].suggestedName = nil
                copy.speakers[index].suggestionReason = nil
                copy.speakers[index].voiceSuggestion = nil
                copy.speakers[index].suggestedVoiceID = nil
                copy.speakers[index].confirmedVoiceID = nil
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(copy) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
