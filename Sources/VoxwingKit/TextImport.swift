import Foundation

public enum TextImport {
    public enum Failure: LocalizedError {
        case noContent, tooLarge, incompleteTurn, invalidClock
        public var errorDescription: String? {
            switch self {
            case .noContent: String(localized: "No readable transcript found. Use UTF-8 text, WebVTT or SubRip subtitles.")
            case .tooLarge: String(localized: "Please import a text file smaller than 16 MB.")
            case .incompleteTurn: String(localized: "A speaker and time are missing their transcript. Check the lines before importing.")
            case .invalidClock: String(localized: "Check the transcript times. Use HH:MM:SS in speaking order.")
            }
        }
    }

    public static func parse(_ text: String, title: String, extension ext: String) throws -> Meeting {
        guard text.utf8.count <= 16_000_000 else { throw Failure.tooLarge }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        var meeting = Meeting(title: title, origin: .imported, appName: ext.uppercased())
        var names: [String: String] = [:]
        func appendLine(_ value: String, start: Double, end: Double, subtitle: Bool) {
            var phrase = value.trimmed
            var who = ""
            if let voice = phrase.prefixMatch(of: /^<v(?:\.[^ >]+)? ([^>]+)>/) {
                who = String(voice.1).trimmed
                phrase = String(phrase[voice.range.upperBound...])
            } else if let named = phrase.prefixMatch(of: /^([^:：<>\n]{1,72})(?:：\s*|:\s+)/) {
                who = String(named.1).trimmed
                phrase = String(phrase[named.range.upperBound...])
            }
            if subtitle {
                phrase = phrase.replacing(/<[^>]+>/, with: "")
                    .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                    .replacingOccurrences(of: "&amp;", with: "&").trimmed
            }
            guard !phrase.isEmpty else { return }
            if names[who] == nil { names[who] = meeting.addSpeaker(name: who) }
            guard let speaker = names[who] else { return }
            meeting.utterances.append(Utterance(speaker: speaker, start: start, end: end, text: phrase, track: .imported))
            meeting.duration = max(meeting.duration, end)
        }
        let subtitle = ["srt", "vtt"].contains(ext.lowercased()) || normalized.hasPrefix("WEBVTT")
            || normalized.prefix(256).prefixMatch(of: /^\s*(?:\d+\s*\n\s*)?(?:\d+:)?\d{2}:\d{2}(?:[.,]\d+)?\s+-->\s+\d{2}:/) != nil
        if subtitle {
            for block in normalized.split(separator: /\n[ \t]*\n/) {
                let rows = block.split(separator: "\n")
                guard let line = rows.firstIndex(where: { $0.contains("-->") }) else { continue }
                let marks = rows[line].components(separatedBy: "-->")
                guard marks.count == 2, let start = seconds(marks[0].trimmed),
                      let end = seconds(String(marks[1].trimmed.prefix { !$0.isWhitespace })), end > start else { continue }
                appendLine(rows.dropFirst(line + 1).joined(separator: " "), start: start, end: end, subtitle: true)
            }
        } else if try parseClockTurns(normalized, into: &meeting) {
            return meeting
        } else {
            for row in normalized.split(separator: "\n") {
                var value = String(row).trimmed
                var start = 0.0
                if let time = value.prefixMatch(of: /^\[([0-9:.,]+)\]\s*/),
                   let offset = seconds(String(time.1)) {
                    start = offset
                    value = String(value[time.range.upperBound...])
                }
                appendLine(value, start: start, end: start, subtitle: false)
            }
        }
        guard !meeting.utterances.isEmpty else { throw Failure.noContent }
        meeting.utterances.sort { $0.start < $1.start }
        return meeting
    }

    /// Some conferencing apps copy a name, a time of day and a paragraph on
    /// separate lines. Parse the paragraph verbatim, including colons inside it.
    private static func parseClockTurns(_ text: String, into meeting: inout Meeting) throws -> Bool {
        guard text.contains(":") else { return false }
        let rows = text.split(whereSeparator: \.isNewline).compactMap { String($0).nonEmpty }
        guard let firstRow = rows.first else { return false }
        // A three-line export can have speech such as "The deadline is 12:30:00".
        // Only accept inline name/time headers when the first header uses that layout.
        let inline = firstRow.contains(":")
        func header(at index: Int) -> (name: String, clock: String, body: Int)? {
            guard index < rows.count, rows[index].prefix(90).count < 90 else { return nil }
            let first = rows[index]
            if inline, let pair = first.wholeMatch(of: /([^:：<>]{1,72}?)\s+(\d{1,2}:\d{2}:\d{2})/) {
                return (String(pair.1).trimmed, String(pair.2), index + 1)
            }
            guard index + 1 < rows.count, first.count <= 72, !first.contains(/[:：<>]/),
                  rows[index + 1].wholeMatch(of: /\d{1,2}:\d{2}:\d{2}/) != nil else { return nil }
            return (first, rows[index + 1], index + 2)
        }
        guard var turn = header(at: 0) else { return false }
        var speakers: [String: String] = [:]
        var previousClock = 0
        var day = 0
        while true {
            guard let value = seconds(turn.clock), value < 86_400 else { throw Failure.invalidClock }
            let clock = Int(value)
            if clock < previousClock {
                guard previousClock - clock > 43_200 else { throw Failure.invalidClock }
                day += 86_400
            }
            previousClock = clock
            let first = meeting.transcriptClockStart ?? clock
            meeting.transcriptClockStart = first
            let offset = Double(day + clock - first)
            var end = turn.body
            while end < rows.count && header(at: end) == nil { end += 1 }
            guard end > turn.body else { throw Failure.incompleteTurn }
            let id = speakers[turn.name] ?? meeting.addSpeaker(name: turn.name)
            speakers[turn.name] = id
            let phrase = rows[turn.body..<end].joined(separator: "\n")
            meeting.utterances.append(Utterance(speaker: id, start: offset, end: offset, text: phrase, track: .imported))
            meeting.duration = offset
            guard let next = header(at: end) else { return true }
            turn = next
        }
    }

    private static func seconds(_ value: String) -> Double? {
        let tokens = value.replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
        guard (2...3).contains(tokens.count), tokens.allSatisfy({ !$0.isEmpty }),
              let seconds = Double(tokens.last ?? ""), seconds >= 0, seconds < 60,
              let minutes = Int(tokens[tokens.count - 2]), (0...59).contains(minutes),
              let hours = Int(tokens.count == 3 ? tokens[0] : "0"), (0...9999).contains(hours) else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }
}
