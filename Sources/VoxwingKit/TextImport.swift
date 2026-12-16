import Foundation

public enum TextImport {
    public enum Failure: LocalizedError {
        case noContent, tooLarge
        public var errorDescription: String? {
            switch self {
            case .noContent: String(localized: "No readable transcript found. Use UTF-8 text, WebVTT or SubRip subtitles.")
            case .tooLarge: String(localized: "Please import a text file smaller than 16 MB.")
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
        if ["srt", "vtt"].contains(ext.lowercased()) || normalized.hasPrefix("WEBVTT") {
            for block in normalized.split(separator: /\n[ \t]*\n/) {
                let rows = block.split(separator: "\n")
                guard let line = rows.firstIndex(where: { $0.contains("-->") }) else { continue }
                let marks = rows[line].components(separatedBy: "-->")
                guard marks.count == 2, let start = seconds(marks[0].trimmed),
                      let end = seconds(String(marks[1].trimmed.prefix { !$0.isWhitespace })), end > start else { continue }
                appendLine(rows.dropFirst(line + 1).joined(separator: " "), start: start, end: end, subtitle: true)
            }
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

    private static func seconds(_ value: String) -> Double? {
        let tokens = value.replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
        guard (2...3).contains(tokens.count), tokens.allSatisfy({ !$0.isEmpty }),
              let seconds = Double(tokens.last ?? ""), seconds >= 0, seconds < 60,
              let minutes = Int(tokens[tokens.count - 2]), (0...59).contains(minutes),
              let hours = Int(tokens.count == 3 ? tokens[0] : "0"), (0...9999).contains(hours) else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }
}
