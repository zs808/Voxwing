import CryptoKit
import Foundation

public struct LibraryRead: Sendable {
    public var meetings: [Meeting] = []
    public var unreadable: [UUID] = []
}

/// One authenticated document per meeting. The UUID is authenticated separately
/// so a valid file cannot be silently transplanted into another recording.
public struct NotebookVault: Sendable {
    public let root: URL
    private let key: SymmetricKey
    private var records: URL { root.appending(path: "Meetings", directoryHint: .isDirectory) }
    private var voicesFile: URL { root.appending(path: "Voices.v1") }

    public init(directory: URL, key: SymmetricKey) throws {
        self.root = directory
        self.key = key
        try Self.makePrivate(directory)
        try Self.makePrivate(records)
    }

    public static func makePrivate(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw CocoaError(.fileWriteInvalidFileName) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    public func directory(for id: UUID) -> URL { records.appending(path: id.uuidString, directoryHint: .isDirectory) }
    public func document(_ id: UUID) -> URL { directory(for: id).appending(path: "Note.v1") }
    public func enhancedAudio(_ track: AudioTrack, for id: UUID) -> URL {
        directory(for: id).appending(path: track.rawValue + ".enhanced.caf")
    }

    public func hasEnhancedAudio(_ track: AudioTrack, for id: UUID) -> Bool {
        let file = enhancedAudio(track, for: id)
        return [file, file.deletingPathExtension().appendingPathExtension("m4a")]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func audio(_ track: AudioTrack, for id: UUID, enhanced: Bool = false) -> URL {
        if enhanced {
            let copy = enhancedAudio(track, for: id)
            if FileManager.default.fileExists(atPath: copy.path) { return copy }
            let archive = copy.deletingPathExtension().appendingPathExtension("m4a")
            if FileManager.default.fileExists(atPath: archive.path) { return archive }
        }
        let original = directory(for: id).appending(path: track.filename)
        let compressed = original.deletingPathExtension().appendingPathExtension("m4a")
        return FileManager.default.fileExists(atPath: original.path) || !FileManager.default.fileExists(atPath: compressed.path)
            ? original : compressed
    }

    public func save(_ meeting: Meeting) throws {
        try Self.makePrivate(directory(for: meeting.id))
        try seal(meeting, at: document(meeting.id), context: "note1/" + meeting.id.uuidString)
    }

    public func load() throws -> LibraryRead {
        let fm = FileManager.default
        let directories = try fm.contentsOfDirectory(at: records, includingPropertiesForKeys: [.isSymbolicLinkKey])
        var result = LibraryRead()
        for folder in directories {
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            do {
                guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
                else { throw CocoaError(.fileReadNoPermission) }
                var meeting: Meeting = try open(document(id), context: "note1/" + id.uuidString)
                guard meeting.id == id else { throw CocoaError(.fileReadCorruptFile) }
                if meeting.state == .recording {
                    meeting.state = .interrupted
                    meeting.warn(String(localized: "Recording stopped unexpectedly. The available tracks and saved notes were recovered."))
                }
                if meeting.recordingEdit == nil {
                    meeting.tracks = AudioTrack.allCases.filter { fm.fileExists(atPath: audio($0, for: id).path) }
                }
                result.meetings.append(meeting)
            } catch {
                result.unreadable.append(id)
            }
        }
        result.meetings.sort { $0.startedAt > $1.startedAt }
        return result
    }

    public func removeAudio(_ id: UUID) throws {
        try clearProcessing(.transcription, for: id)
        for track in AudioTrack.allCases {
            let base = directory(for: id).appending(path: track.rawValue)
            for ext in ["caf", "m4a", "partial.m4a", "enhanced.caf", "enhanced.m4a",
                        "enhanced.partial.caf", "enhanced.partial.m4a"] {
                let url = base.appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
        }
    }

    public func erase(_ id: UUID) throws {
        try FileManager.default.removeItem(at: directory(for: id))
    }

    /// Private sidecars never enter an export, transcript revision, or search index.
    public enum ProcessingFile: String, Sendable {
        case transcription = "PendingTranscript.v1"
        case requests = "ModelRequests.v1"
    }

    public func processing<T: Decodable>(_ type: T.Type, file: ProcessingFile, for id: UUID) throws -> T? {
        let url = directory(for: id).appending(path: file.rawValue)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try open(url, context: file.rawValue + "/" + id.uuidString)
    }

    public func hasPendingTranscript(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: directory(for: id).appending(path: ProcessingFile.transcription.rawValue).path)
    }

    public func saveProcessing<T: Encodable>(_ value: T, file: ProcessingFile, for id: UUID) throws {
        // Do not recreate a deleted meeting for a late callback.
        let url = directory(for: id).appending(path: file.rawValue)
        try seal(value, at: url, context: file.rawValue + "/" + id.uuidString)
    }

    public func clearProcessing(_ file: ProcessingFile, for id: UUID) throws {
        let url = directory(for: id).appending(path: file.rawValue)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    public func loadVoices() throws -> [KnownVoice] {
        guard FileManager.default.fileExists(atPath: voicesFile.path) else { return [] }
        return try open(voicesFile, context: "voices1")
    }

    public func saveVoices(_ voices: [KnownVoice]) throws {
        try seal(voices, at: voicesFile, context: "voices1")
    }

    public func loadSettings<T: Decodable>(_ type: T.Type) throws -> T? {
        let url = root.appending(path: "Settings.v1")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try open(url, context: "settings1")
    }

    public func saveSettings<T: Encodable>(_ settings: T) throws {
        try seal(settings, at: root.appending(path: "Settings.v1"), context: "settings1")
    }

    /// Store the layout and its undo snapshot together, separately from the
    /// source meetings, agent exports, user preferences and voice directory.
    public func loadOrganization<T: Decodable>(_ type: T.Type) throws -> T? {
        let url = root.appending(path: "Organization.v1")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try open(url, context: "organization1")
    }

    public func saveOrganization<T: Encodable>(_ value: T) throws {
        try seal(value, at: root.appending(path: "Organization.v1"), context: "organization1")
    }

    private func seal<T: Encodable>(_ value: T, at url: URL, context: String) throws {
        let data = try JSONEncoder().encode(value)
        let box = try AES.GCM.seal(data, using: key, authenticating: Data(context.utf8))
        guard let combined = box.combined else { throw CocoaError(.fileWriteUnknown) }
        try combined.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func open<T: Decodable>(_ url: URL, context: String) throws -> T {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
        let data = try AES.GCM.open(box, using: key, authenticating: Data(context.utf8))
        return try JSONDecoder().decode(T.self, from: data)
    }
}
