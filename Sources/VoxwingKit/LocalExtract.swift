import Foundation

/// A quotation-based fallback for Macs without an available generative model.
/// Every proposed commitment, question and decision keeps its original source.
public enum LocalExtract {
    public static func recap(for meeting: Meeting) -> Recap {
        let source = meeting.recapSource
        let shorts = source.shortTurnIDs
        let eligible = source.utterances.filter { line in
            line.text.trimmed.count > 6 || line.text.unicodeScalars.contains { $0.properties.isIdeographic }
        }
        var result: [RecapItem] = []
        var seen = Set<String>()
        for line in eligible {
            let sentence = line.text.trimmed
            let key = sentence.normalized
            guard seen.insert(key).inserted else { continue }
            let kind: ItemKind
            if sentence.hasSuffix("?") || sentence.hasSuffix("？") {
                kind = .question
            } else if sentence.contains(/未决定|没[有]?决定|尚未确定|不决定|没有风险|无风险|不存在风险|不是我负责|我不负责|我不会|不用我来|别交给我/) {
                continue
            } else if sentence.contains(/我来|我负责|我会|交给我/) || key.contains(/\b(i'll|i will|i can take|i'm going to|let me|je vais|je m'occupe|je peux prendre|ich werde|voy a)\b/) {
                kind = .action
            } else if sentence.contains(/(我们|会议|大家|最终|已经|已)决定|决定(了)?(采用|使用|改为|由|推迟|暂停|取消|上线|保留|不再)|确定采用|达成一致|一致同意/) || key.contains(/\b(decided|agreed|we chose|approved|we're going with|let's go with|on a decide|on valide|retenu|beschlossen|acordamos)\b/) {
                kind = .decision
            } else if sentence.contains(/风险|阻塞|受阻/) || key.contains(/\b(blocked|risk|blocker|risque|bloque|obstacle|problem|probl[eè]me)\b/) {
                kind = .risk
            } else { continue }
            let body = String(sentence.prefix(550))
            let owner = kind == .action && !shorts.contains(line.id) && line.voiceIssue == nil ? line.speaker : nil
            result.append(RecapItem(kind: kind, body: body, owner: owner, citation: line.id))
        }

        // Punctuation alone cannot tell which questions remain open. Sample
        // long discussions across the meeting and retain all cited actions.
        let questions = result.filter { $0.kind == .question }
        if questions.count > 8 {
            let selected = Set((0..<8).map { questions[$0 * (questions.count - 1) / 7].id })
            result.removeAll { $0.kind == .question && !selected.contains($0.id) }
        }

        // Pick representative lines throughout, rather than a string of introductions.
        let candidates = eligible.filter { $0.text.count > 28 && $0.text.count < 330 }
        let pool = candidates.isEmpty ? eligible : candidates
        let examples = (0..<min(3, pool.count)).map { pool[$0 * pool.count / min(3, pool.count)] }
        let decisions = Set(result.filter { $0.kind == .decision }.compactMap(\.citation))
        let summary = examples.filter { !decisions.contains($0.id) }.map { String($0.text.prefix(300)) }
        let overview = eligible.isEmpty ? String(meeting.notes.trimmed.prefix(650)) : summary.joined(separator: " ")
        if result.isEmpty {
            result = examples.map { RecapItem(kind: .topic, body: String($0.text.prefix(550)), citation: $0.id) }
        }
        var recap = Recap(overview: overview, items: result, generatedBy: String(localized: "Local excerpts"))
        recap.validateMentions(allowed: Set(source.speakers.map(\.id)))
        recap.includesNotes = eligible.isEmpty && !overview.isEmpty
        return recap
    }

    public static func relatedLines(question: String, in meetings: [Meeting], limit: Int = 6) -> [(UUID, Utterance)] {
        if let kind = ItemKind.allCases.first(where: { $0.title.normalized == question.trimmed.normalized }) {
            var linked: [(UUID, Utterance)] = []
            for note in meetings {
                let cited = Set(note.recap.items.filter { $0.kind == kind && !$0.done }.compactMap(\.citation))
                linked += note.utterances.filter { cited.contains($0.id) }.map { (note.id, $0) }
            }
            if !linked.isEmpty { return Array(linked.prefix(max(0, limit))) }
        }
        let words = words(in: question)
        var matches: [(UUID, Utterance, Int)] = []
        for note in meetings {
            let shorts = note.shortTurnIDs
            for line in note.utterances {
                let score = words.intersection(self.words(in: line.text + " " + note.turnLabel(line, shorts: shorts))).count
                if score > 0 { matches.append((note.id, line, score)) }
            }
        }
        return matches.sorted { $0.2 > $1.2 }.prefix(max(0, limit)).map { ($0.0, $0.1) }
    }

    private static func words(in phrase: String) -> Set<String> {
        let stop: Set<String> = ["the", "and", "have", "what", "for", "are", "was", "did", "that", "can", "you",
                                 "who", "where", "why", "how", "when", "will", "would", "could", "should", "our",
                                 "les", "des", "sur", "qui", "que", "est"]
        let normalized = phrase.normalized
        var terms = Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count > 2 && !stop.contains($0) })
        // Adjacent Han pairs also match inside longer unspaced sentences.
        var previous: Unicode.Scalar?
        for scalar in normalized.unicodeScalars {
            guard scalar.properties.isIdeographic else { previous = nil; continue }
            if let previous { terms.insert(String(previous) + String(scalar)) }
            previous = scalar
        }
        return terms
    }
}

extension String {
    public var normalized: String {
        folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "’", with: "'")
    }
}
