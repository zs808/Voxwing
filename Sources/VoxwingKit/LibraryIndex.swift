import Foundation
import SQLite3

/// Rebuilt at launch from authenticated notes. No plaintext search database or
/// user-provided SQL is written to the filesystem.
public final class LibraryIndex {
    private let connection: OpaquePointer
    public enum Failure: LocalizedError {
        case unavailable
        public var errorDescription: String? { "The in-memory search index could not be updated." }
    }

    public init() throws {
        var handle: OpaquePointer?
        guard sqlite3_open(":memory:", &handle) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw Failure.unavailable
        }
        connection = handle
        try execute("PRAGMA temp_store = MEMORY")
        try execute("CREATE VIRTUAL TABLE notes USING fts5(id UNINDEXED, title, details, transcript, tokenize = 'unicode61 remove_diacritics 2')")
    }

    deinit { sqlite3_close(connection) }

    public func update(_ meeting: Meeting) throws {
        let metadata = [meeting.appName, meeting.tags.joined(separator: " "), meeting.speakers.map(\.label).joined(separator: " "),
                        meeting.notes, meeting.summaryText, meeting.bookmarks.map(\.text).joined(separator: " ")]
        try execute("BEGIN")
        do {
            try delete(meeting.id)
            try execute("INSERT INTO notes VALUES(?, ?, ?, ?)", [
                meeting.id.uuidString, tokens(meeting.title), tokens(metadata.joined(separator: "\n")),
                tokens(meeting.utterances.map(\.text).joined(separator: "\n")),
            ])
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func delete(_ id: UUID) throws {
        try execute("DELETE FROM notes WHERE id = ?", [id.uuidString])
    }

    public func search(_ query: String) throws -> [UUID] {
        let words = query.prefix(512).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !words.isEmpty else { return [] }
        let expression = words.prefix(32).map { "\"\(tokens(String($0)))\"*" }.joined(separator: " AND ")
        var result: [UUID] = []
        try execute("SELECT id FROM notes WHERE notes MATCH ? ORDER BY bm25(notes,0,10,5,1)", [expression]) { stmt in
            if let col = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: col)) { result.append(id) }
        }
        return result
    }

    // SQLite's default tokenizer treats a continuous Chinese sentence as one
    // word. Index ideographs separately and query them as an ordered phrase.
    private func tokens(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if scalar.properties.isIdeographic {
                result.append(" ")
                result.unicodeScalars.append(scalar)
                result.append(" ")
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private func execute(_ sql: String, _ bindings: [String] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else { throw Failure.unavailable }
        defer { sqlite3_finalize(pointer) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in bindings.enumerated() {
            guard sqlite3_bind_text(pointer, Int32(i + 1), value, -1, transient) == SQLITE_OK else { throw Failure.unavailable }
        }
        while true {
            switch sqlite3_step(pointer) {
            case SQLITE_ROW: row(pointer)
            case SQLITE_DONE: return
            default: throw Failure.unavailable
            }
        }
    }
}
