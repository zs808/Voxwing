import Foundation

/// Budget only the text recap path. Audio clips and interactive questions have separate limits.
struct RecapText {
    struct Row {
        let line: Int?
        let prefix: String
        let body: String
        var text: String { prefix + body }

        /// Repeat the citation and speaker marker when a single turn
        /// exceeds the character limit of an audio request.
        func audioRows(limit: Int) -> [(Int?, String)] {
            let width = limit - prefix.count
            guard width > 0, body.count > width else { return [(line, text)] }
            var rows: [(Int?, String)] = []
            var rest = body[...]
            while !rest.isEmpty {
                let part = rest.prefix(width)
                rows.append((line, prefix + part))
                rest = rest[part.endIndex...]
            }
            return rows
        }
    }

    let rows: [Row]
    var text: String { rows.map(\.text).joined(separator: "\n") }
    var lines: Set<Int> { Set(rows.compactMap(\.line)) }

    // Approximate tokens without sending meeting content to a tokenizer service.
    // Count CJK more densely than Latin text, including transcript numbering and punctuation.
    static func tokens(_ text: String) -> Int { (units(text) + 2) / 3 }

    private static func units(_ text: String) -> Int {
        var units = 0
        for byte in text.utf8 {
            switch byte {
            case 48...57, 65...90, 97...122, 32, 128...255: units += 1
            default: units += 3
            }
        }
        return units
    }

    static func budget(window: Int?, instructions: String, section: String) throws -> Int {
        // When a model has no advertised window, try the complete input once.
        guard let window else { return .max }
        let output = min(window / 4, 16_384)
        let remaining = window - output - window / 20 - max(tokens(instructions), tokens(section)) - 256
        guard remaining >= 128 else { throw ModelError.contextExceeded }
        return remaining
    }

    /// Reduce only a rejected input. Unrelated failures (including a truncated
    /// response, rate limiting or a timeout) must never replay a paid request.
    static func reducedBudget(after error: Error, input: String, budget: Int) throws -> Int {
        try Task.checkCancellation()
        guard let failure = error as? ModelError, failure == .contextExceeded || failure == .http(413) else { throw error }
        let smaller = min(budget, tokens(input)) / 2
        guard smaller >= 64 else { throw error }
        return smaller
    }

    /// Split on original rows first. A very long single turn keeps its citation
    /// ID on each fragment. User notes have no ID even when they contain digits.
    static func batches(_ rows: [Row], budget: Int) -> [Self] {
        guard !rows.isEmpty, budget > 0 else { return [] }
        if budget == .max { return [Self(rows: rows)] }
        var result: [Self] = []
        var current: [Row] = []
        var used = 0
        func flush() {
            if !current.isEmpty { result.append(Self(rows: current)) }
            current = []
            used = 0
        }
        for row in rows {
            let size = tokens(row.text)
            if used + size + 1 > budget { flush() }
            if size <= budget {
                used += size + (current.isEmpty ? 0 : 1)
                current.append(row)
                continue
            }
            // Repeat the trusted header so the model can cite each fragment.
            let header = units(row.prefix)
            var fragment = ""
            var length = header
            for character in row.body {
                let cost = units(String(character))
                if (length + cost + 2) / 3 > budget && !fragment.isEmpty {
                    result.append(Self(rows: [Row(line: row.line, prefix: row.prefix, body: fragment)]))
                    fragment = ""
                    length = header
                }
                fragment.append(character)
                length += cost
            }
            current.append(Row(line: row.line, prefix: row.prefix, body: fragment))
            used = (length + 2) / 3
        }
        flush()
        return result
    }
}
