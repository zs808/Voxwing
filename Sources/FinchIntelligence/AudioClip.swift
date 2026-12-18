import Darwin
import Foundation

/// One bounded recording per request. Never pass an arbitrary URL or a local path to a provider.
struct AudioClip: Sendable {
    let format: String
    let data: Data
    var base64: String { data.base64EncodedString() }
    var dataURL: String { "data:\(format == "wav" ? "audio/wav" : "audio/mpeg");base64,\(base64)" }

    // Inline data URLs include the MIME prefix and base64 expansion. Reserve
    // the longer prefix and round down to a complete base64 quartet.
    static func byteLimit(inline: Bool) -> Int {
        inline ? (50 * 1_024 * 1_024 - "data:audio/mpeg;base64,".utf8.count) / 4 * 3 : 20 * 1_024 * 1_024
    }

    static func load(_ url: URL?, inline: Bool = false) throws -> AudioClip? {
        guard let url else { return nil }
        try Task.checkCancellation()
        let format = url.pathExtension.lowercased()
        guard url.isFileURL, url.host?.isEmpty != false, ["wav", "mp3"].contains(format) else {
            throw ModelError.invalidAudio
        }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw ModelError.invalidAudio }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else {
            throw ModelError.invalidAudio
        }
        let limit = byteLimit(inline: inline)
        guard attributes.st_size <= limit else { throw ModelError.audioTooLarge }
        guard let data = try? handle.read(upToCount: limit + 1), data.count == attributes.st_size else {
            throw ModelError.invalidAudio
        }
        // Check the container before sending anything. An extension alone could identify an unrelated file.
        if format == "wav" {
            guard data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WAVE".utf8) else {
                throw ModelError.invalidAudio
            }
        } else if !data.starts(with: "ID3".utf8) && !(data.count >= 2 && data[0] == 0xff && data[1] & 0xe0 == 0xe0) {
            throw ModelError.invalidAudio
        }
        try Task.checkCancellation()
        return AudioClip(format: format, data: data)
    }
}
