import Foundation

enum RecapDecoder {
    static func decode(_ text: String, meeting: Meeting, permittedLines: Set<Int>, model: String,
                       automatic: Bool = false, title: Bool = false) throws -> Recap {
        guard let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), last > first,
              let value = try? JSONSerialization.jsonObject(with: Data(text[first...last].utf8)) as? [String: Any]
        else { throw IntelligenceFailure.invalidSummary }
        let speakers = Set(meeting.speakers.map(\.id))
        let rawItems = value["items"] as? [[String: Any]] ?? []
        let overview = String((value["overview"] as? String ?? "").trimmed.prefix(12_000))
        var items: [RecapItem] = []
        for raw in rawItems.prefix(250) {
            guard let kind = ItemKind(rawValue: raw["kind"] as? String ?? ""),
                  let body = (raw["body"] as? String)?.nonEmpty else { continue }
            let owner = (raw["owner"] as? String).flatMap { speakers.contains($0) ? $0 : nil }
            let index = raw["line"] as? Int ?? Int(raw["line"] as? String ?? "") ?? 0
            let citation = permittedLines.contains(index) && index > 0 && index <= meeting.utterances.count
                ? meeting.utterances[index - 1].id : nil
            let due = String((raw["due"] as? String ?? "").trimmed.prefix(140))
            items.append(RecapItem(kind: kind, body: String(body.prefix(2_000)), owner: owner, citation: citation, due: due))
        }
        guard !overview.isEmpty || !items.isEmpty else { throw IntelligenceFailure.invalidSummary }
        var recap = Recap(overview: overview, items: items, generatedBy: model)
        recap.validateMentions(allowed: speakers)
        if automatic { recap.automaticTemplate = NoteTemplate.reported(value["template"] as? String)?.rawValue }
        if title, let proposed = (value["title"] as? String)?.nonEmpty,
           proposed.count <= 80, proposed.utf8.count <= 320,
           proposed.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil,
           !proposed.contains("[["), !proposed.contains("<meeting topic>"),
           proposed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
            recap.proposedTitle = proposed
        }
        return recap
    }
}
