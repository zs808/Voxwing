import Foundation

/// A narrow projection of the current in-memory library. Never serialize a
/// Meeting wholesale: it also carries invitees, historical notes and voice hints.
enum AgentDataset {
    static func evaluate(_ request: AgentQuery, meetings: [Meeting]) throws -> Data {
        try request.validate()
        let visible = meetings.filter(\.agentReadable)
        var page: [String: Any]
        switch request.tool {
        case .batch:
            page = try batch(request, visible: visible)
        case .get:
            guard let meeting = visible.first(where: { $0.id == request.id }) else { throw AgentFailure.notFound }
            page = details(meeting, request)
        case .list, .search:
            let matches: [Meeting]
            if let query = request.query {
                // SQLite is memory-only. Build for shared records exclusively:
                // even relevance order must not depend on private meetings.
                let index = try LibraryIndex()
                var byID: [UUID: Meeting] = [:]
                for meeting in visible {
                    try Task.checkCancellation()
                    var searchable = meeting
                    searchable.appName = ""
                    searchable.tags = []
                    searchable.bookmarks = []
                    try index.update(searchable)
                    byID[meeting.id] = meeting
                }
                matches = try index.search(query).compactMap { byID[$0] }
            } else {
                matches = visible.sorted(by: newestFirst)
            }
            page = paged(matches, key: "meetings", request: request, project: summary)
        case .followUps:
            let selected = visible.filter { request.id == nil || $0.id == request.id }
            guard request.id == nil || !selected.isEmpty else { throw AgentFailure.notFound }
            var actions: [(Meeting, RecapItem)] = []
            for meeting in selected.sorted(by: newestFirst) {
                try Task.checkCancellation()
                actions.append(contentsOf: meeting.openActions.map { (meeting, $0) })
            }
            page = paged(actions, key: "followUps", request: request) { pair in
                var row = item(pair.1, in: pair.0)
                row["meetingID"] = pair.0.id.uuidString
                row["title"] = clipped(pair.0.title, 512)
                return row
            }
        }
        let data = try JSONSerialization.data(withJSONObject: page, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= AgentSocket.responseLimit else { throw AgentFailure.tooLarge }
        return data
    }

    /// One bounded page across the requested meetings. Metadata is emitted once,
    /// and row positions always refer to the original transcript.
    private static func batch(_ request: AgentQuery, visible: [Meeting]) throws -> [String: Any] {
        let ids = request.ids ?? []
        let fields = Set(request.fields ?? (request.columns == nil ? ["title", "transcriptLines"] : []))
        let columns = request.columns ?? []
        let start = request.index ?? 0
        let wanted = Set(ids)
        var records: [UUID: Meeting] = [:]
        for note in visible where wanted.contains(note.id) { records[note.id] = note }
        var results: [[String: Any]] = []
        var page: [String: Any] = [:]
        var remaining = request.limit
        var budget = 32 * 1024
        if !columns.isEmpty { page["columns"] = columns }
        for index in start..<ids.count {
            try Task.checkCancellation()
            let offset = index == start ? request.offset : 0
            var row: [String: Any] = ["index": index]
            guard let note = records[ids[index]] else {
                row["unavailable"] = true
                results.append(row)
                continue
            }
            guard offset <= note.utterances.count else { throw AgentFailure.invalid }
            if offset > 0 && offset == note.utterances.count { continue }
            let stats = offset == 0 && fields.contains("speakerStats")
            let needsSpeaker = stats || columns.contains("speakerID") || columns.contains("speaker")
            let shorts = needsSpeaker ? note.shortTurnIDs : []
            var codes: [String: Int] = [:]
            if needsSpeaker {
                for (n, speaker) in note.speakers.enumerated() { codes[speaker.id] = n + 1 }
            }
            func code(_ line: Utterance) -> Int {
                shorts.contains(line.id) ? 0 : codes[line.speaker] ?? 0
            }
            if offset == 0 {
                for key in fields {
                    switch key {
                    case "title": row[key] = clipped(note.title, 512)
                    case "startedAt": row[key] = note.startedAt.ISO8601Format()
                    case "durationSeconds": row[key] = note.duration.isFinite ? note.duration : 0
                    case "transcriptLines": row[key] = note.utterances.count
                    case "openFollowUps": row[key] = note.openActions.count
                    case "overview": row[key] = clipped(note.render(note.recap.overview), 8192)
                    case "notes":
                        row[key] = clipped(note.notes, 16_384)
                        if note.notes.utf8.count > 16_384 { row["notesTruncated"] = true }
                    case "items":
                        row[key] = note.recap.items.prefix(100).map { item($0, in: note) }
                        if note.recap.items.count > 100 { row["itemsTruncated"] = true }
                    case "speakerStats":
                        var counts: [Int: (name: String, count: Int, seconds: Double)] = [:]
                        for line in note.utterances {
                            let id = code(line)
                            if counts[id] == nil {
                                counts[id] = (clipped(note.turnLabel(line, shorts: shorts), 256), 0, 0)
                            }
                            counts[id]?.count += 1
                            counts[id]?.seconds += max(0, line.end - line.start)
                        }
                        row[key] = counts.keys.sorted().compactMap { id -> [Any]? in
                            guard let value = counts[id] else { return nil }
                            return [id, value.name, value.count, (value.seconds * 100).rounded() / 100]
                        }
                    default: throw AgentFailure.invalid
                    }
                }
            }
            let cost = try JSONSerialization.data(withJSONObject: row).count
            if !results.isEmpty && (cost > budget || remaining == 0) {
                page["next"] = ["index": index, "offset": 0]
                break
            }
            budget -= cost
            if !columns.isEmpty {
                var rows: [[Any]] = []
                var truncated: [Int] = []
                for position in offset..<note.utterances.count {
                    try Task.checkCancellation()
                    let line = note.utterances[position]
                    let values: [Any] = try columns.map { key -> Any in
                        switch key {
                        case "id": return line.id.uuidString
                        case "speakerID": return code(line)
                        case "speaker": return clipped(note.turnLabel(line, shorts: shorts), 256)
                        case "text": return clipped(line.text, 4096)
                        case "start": return line.start
                        case "end": return line.end
                        case "overlap": return line.overlap
                        default: throw AgentFailure.invalid
                        }
                    }
                    let size = try JSONSerialization.data(withJSONObject: values).count + 1
                    if remaining == 0 || (size > budget && !(results.isEmpty && rows.isEmpty)) {
                        page["next"] = ["index": index, "offset": position]
                        break
                    }
                    if columns.contains("text") && line.text.utf8.count > 4096 { truncated.append(position) }
                    rows.append(values)
                    remaining -= 1
                    budget -= size
                }
                if !rows.isEmpty || note.utterances.isEmpty {
                    row["rows"] = rows
                    if !truncated.isEmpty { row["truncated"] = truncated }
                } else { break }
            }
            if stats { page["statsColumns"] = ["speakerID", "speaker", "lines", "seconds"] }
            results.append(row)
            if page["next"] != nil { break }
        }
        page["meetings"] = results
        return page
    }

    private static func newestFirst(_ a: Meeting, _ b: Meeting) -> Bool {
        if a.startedAt == b.startedAt { return a.id.uuidString < b.id.uuidString }
        return a.startedAt > b.startedAt
    }

    private static func summary(_ meeting: Meeting) -> [String: Any] {
        [
            "id": meeting.id.uuidString,
            "title": clipped(meeting.title, 512),
            "startedAt": meeting.startedAt.ISO8601Format(),
            "durationSeconds": meeting.duration.isFinite ? meeting.duration : 0,
            "transcriptLines": meeting.utterances.count,
            "openFollowUps": meeting.openActions.count,
        ]
    }

    private static func details(_ meeting: Meeting, _ request: AgentQuery) -> [String: Any] {
        var row = summary(meeting)
        row["overview"] = clipped(meeting.render(meeting.recap.overview), 8192)
        row["items"] = meeting.recap.items.prefix(100).map { item($0, in: meeting) }
        row["itemsTruncated"] = meeting.recap.items.count > 100
        if request.notes {
            row["notes"] = clipped(meeting.notes, 16_384)
            row["notesTruncated"] = meeting.notes.utf8.count > 16_384
        }
        if request.transcript {
            let shorts = meeting.shortTurnIDs
            let page = paged(meeting.utterances, key: "transcript", request: request) { line in
                [
                    "id": line.id.uuidString, "start": line.start, "end": line.end,
                    "speaker": clipped(meeting.turnLabel(line, shorts: shorts), 256), "overlap": line.overlap,
                    "text": clipped(line.text, 4096), "truncated": line.text.utf8.count > 4096,
                ]
            }
            row.merge(page) { _, value in value }
        }
        return row
    }

    private static func item(_ item: RecapItem, in meeting: Meeting) -> [String: Any] {
        var row: [String: Any] = [
            "kind": item.kind.rawValue,
            "body": clipped(meeting.render(item.body), 1024),
        ]
        if let owner = item.owner { row["owner"] = clipped(meeting.label(owner), 256) }
        if let citation = meeting.citation(item) {
            row["utteranceID"] = citation.id.uuidString
            row["start"] = citation.start
        }
        if item.kind == .action {
            row["done"] = item.done
            if !item.due.isEmpty { row["due"] = clipped(item.due, 256) }
        }
        return row
    }

    private static func paged<T>(
        _ values: [T], key: String, request: AgentQuery, project: (T) -> [String: Any]
    ) -> [String: Any] {
        let slice = values.dropFirst(request.offset).prefix(request.limit)
        var page: [String: Any] = [key: slice.map(project), "total": values.count, "offset": request.offset]
        if slice.endIndex < values.count { page["nextOffset"] = slice.endIndex }
        return page
    }

    private static func clipped(_ text: String, _ bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        return String(decoding: text.utf8.prefix(bytes), as: UTF8.self) + "…"
    }
}
