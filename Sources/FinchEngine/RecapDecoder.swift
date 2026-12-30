import Foundation

enum RecapDecoder {
    /// A person mentioned as a reviewer is not an assignee. Carry this
    /// distinction through synthesis, including when several tasks share a row.
    struct Synthesis {
        let codes: Set<String>
        let owners: Set<String>
        private let byLine: [UUID: Set<String>]

        init(input: String, items: [RecapItem]) {
            let assigned = Set(items.compactMap(\.owner))
            owners = assigned
            codes = assigned.union(input.matches(of: /\[\[(p[0-9]+)\]\]/).map { String($0.output.1) })
            var linked: [UUID: Set<String>] = [:]
            for item in items {
                guard let line = item.citation, let person = item.owner else { continue }
                linked[line, default: []].insert(person)
            }
            byLine = linked
        }

        func permits(_ id: String, line: UUID?) -> Bool {
            if let line { return byLine[line]?.contains(id) == true }
            return owners.contains(id)
        }
    }

    static func decode(_ text: String, meeting: Meeting, permittedLines: Set<Int>, model: String,
                       title: Bool = false, synthesis: Synthesis? = nil) throws -> Recap {
        guard let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), last > first,
              let value = try? JSONSerialization.jsonObject(with: Data(text[first...last].utf8)) as? [String: Any]
        else { throw IntelligenceFailure.invalidSummary }
        let people = People(meeting, lines: permittedLines, synthesisCodes: synthesis?.codes)
        let rawItems = value["items"] as? [[String: Any]] ?? []
        let overview = String((value["overview"] as? String ?? "").trimmed.prefix(12_000))
        var items: [RecapItem] = []
        for raw in rawItems.prefix(250) {
            guard let kind = ItemKind(rawValue: raw["kind"] as? String ?? ""),
                  let body = (raw["body"] as? String)?.nonEmpty else { continue }
            let index = raw["line"] as? Int ?? Int(raw["line"] as? String ?? "") ?? 0
            let line = permittedLines.contains(index) && index > 0 && index <= meeting.utterances.count
                ? meeting.utterances[index - 1] : nil
            let owner = (raw["owner"] as? String).flatMap { value -> String? in
                guard let id = people.owner(value, cited: line?.text),
                      synthesis?.permits(id, line: line?.id) != false else { return nil }
                return id
            }
            let due = String((raw["due"] as? String ?? "").trimmed.prefix(140))
            let deadline = kind == .action && !["?", "null", "unknown", "n/a", "未指定", "无"].contains(due.lowercased()) ? due : ""
            items.append(RecapItem(kind: kind, body: people.link(String(body.prefix(2_000)), cited: line?.text),
                                   owner: owner, citation: line?.id, due: deadline))
        }
        guard !overview.isEmpty || !items.isEmpty else { throw IntelligenceFailure.invalidSummary }
        var recap = Recap(overview: people.link(overview), items: items, generatedBy: model)
        recap.validateMentions(allowed: people.codes)
        if title, let proposed = (value["title"] as? String)?.nonEmpty,
           proposed.count <= 80, proposed.utf8.count <= 320,
           proposed.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil,
           !proposed.contains("[["), !proposed.contains("<meeting topic>"),
           proposed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
            recap.proposedTitle = proposed
        }
        return recap
    }

    /// The model only sees speaker codes and the words already in the input.
    /// Resolve explicitly bracketed names locally. Never guess from a suggestion,
    /// a directory entry, a similar spelling or an ambiguous display name.
    private struct People {
        let codes: Set<String>
        let names: [String: String]
        let allNames: [String]
        let evidence: [String]

        init(_ meeting: Meeting, lines: Set<Int>, synthesisCodes: Set<String>?) {
            let spoken = lines.compactMap { index -> Utterance? in
                guard index > 0 && index <= meeting.utterances.count else { return nil }
                return meeting.utterances[index - 1]
            }
            let people = meeting.speakers.filter { !$0.isNoise }
            let shorts = meeting.shortTurnIDs
            let allowed = synthesisCodes ?? Set(spoken.compactMap {
                shorts.contains($0.id) || $0.voiceIssue != nil ? nil : $0.speaker
            })
            codes = Set(people.map(\.id)).intersection(allowed)
            // The old name is kept for undo only. Explicit model-provided
            // codes still follow the same rules as every other speaker.
            let groups = Dictionary(grouping: people.filter { !$0.isMixed && !$0.name.trimmed.isEmpty }, by: { $0.name.trimmed })
            names = groups.compactMapValues { $0.count == 1 ? $0[0].id : nil }
            allNames = Array(groups.keys)
            evidence = spoken.map(\.text)
        }

        private func named(_ name: String, cited: String?) -> String? {
            guard let id = names[name], codes.contains(id) else { return nil }
            let longer = allNames.filter { $0 != name && $0.contains(name) }.sorted { $0.count > $1.count }
            func word(_ c: Character?) -> Bool {
                guard let c, c.isLetter || c.isNumber else { return false }
                return String(c).wholeMatch(of: /\p{Han}/) == nil
            }
            for line in cited.map({ [$0] }) ?? evidence where line.contains(name) {
                // A shorter name nested inside a longer name is not evidence.
                let text = longer.reduce(line) { $0.replacingOccurrences(of: $1, with: " ") }
                for r in text.ranges(of: name) {
                    if word(name.first) && word(text[..<r.lowerBound].last) { continue }
                    if word(name.last) && word(text[r.upperBound...].first) { continue }
                    return id
                }
            }
            return nil
        }

        func owner(_ raw: String, cited: String?) -> String? {
            var code = raw.trimmed
            if code.hasPrefix("[["), code.hasSuffix("]]") { code = String(code.dropFirst(2).dropLast(2)).trimmed }
            if codes.contains(code) { return code }
            guard let cited else { return nil }
            return named(code, cited: cited)
        }

        func link(_ text: String, cited: String? = nil) -> String {
            guard text.contains("[[") else { return text }
            return text.replacing(/\[\[([^\[\]\r\n]{1,120})\]\]/) { match in
                let key = String(match.output.1).trimmed
                if key.wholeMatch(of: /p[0-9]+/) != nil { return "[[\(key)]]" }
                return named(key, cited: cited).map { "[[\($0)]]" } ?? key
            }
        }
    }
}
