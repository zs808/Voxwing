import AVFoundation
import Foundation

extension AudioFiles {
    /// File-based consumers receive only the edited range. Normal playback streams the sources directly.
    public struct RenderedTrack: Sendable {
        public let url: URL
        let temporary: Bool
        public func cleanUp() {
            if temporary { try? FileManager.default.removeItem(at: url) }
        }
    }

    @concurrent public static func resolved(_ note: Meeting, track: AudioTrack, vault: NotebookVault,
                                            enhanced: Bool = false) async throws -> RenderedTrack {
        guard note.recordingEdit != nil else {
            return RenderedTrack(url: vault.audio(track, for: note.id, enhanced: enhanced), temporary: false)
        }
        return try render(note, track: track, vault: vault, enhanced: enhanced, range: 0..<note.duration)
    }

    public static func reference(_ note: Meeting, track: AudioTrack, vault: NotebookVault,
                                 enhanced: Bool = false, start: Double, duration: Double) throws -> Data {
        if note.recordingEdit == nil {
            return try AudioCompression.reference(from: vault.audio(track, for: note.id, enhanced: enhanced),
                                                   start: start, duration: duration)
        }
        let file = try render(note, track: track, vault: vault, enhanced: enhanced, range: start..<(start + duration))
        defer { file.cleanUp() }
        return try AudioCompression.reference(from: file.url, start: 0, duration: duration)
    }

    static func render(_ note: Meeting, track: AudioTrack, vault: NotebookVault,
                       enhanced: Bool, range: Range<Double>) throws -> RenderedTrack {
        guard let edit = note.recordingEdit, !range.isEmpty, range.lowerBound >= 0, range.upperBound < 1e9
        else { throw Failure.invalidLength }
        let target = URL.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        let writer = try writableFile(target)
        var complete = false
        defer {
            writer.close()
            if !complete { try? FileManager.default.removeItem(at: target) }
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 16_384),
              let channel = buffer.int16ChannelData?[0] else { throw Failure.format }
        func frame(_ seconds: Double) -> Int64 { Int64((seconds * rate).rounded()) }
        var position = frame(range.lowerBound)
        func copy(until end: Int64, from reader: AVAudioFile? = nil) throws {
            while position < end {
                try Task.checkCancellation()
                let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), end - position))
                if let reader, reader.framePosition < reader.length {
                    try reader.read(into: buffer, frameCount: count)
                    guard buffer.frameLength > 0 else { throw Failure.conversion }
                } else {
                    buffer.frameLength = count
                    channel.update(repeating: 0, count: Int(count))
                }
                try writer.write(from: buffer)
                position += Int64(buffer.frameLength)
            }
        }
        for piece in edit.pieces where piece.tracks.contains(track) && piece.end > range.lowerBound && piece.start < range.upperBound {
            let source = vault.audio(track, for: piece.source, enhanced: enhanced)
            let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatInt16, interleaved: false)
            guard file.processingFormat.sampleRate == rate, file.processingFormat.channelCount == 1 else { throw Failure.format }
            try copy(until: frame(piece.start))
            file.framePosition = min(file.length, frame(piece.offset) + position - frame(piece.start))
            try copy(until: frame(min(piece.end, range.upperBound)), from: file)
        }
        try copy(until: frame(range.upperBound))
        complete = true
        return RenderedTrack(url: target, temporary: true)
    }

    @concurrent public static func exportRecording(_ note: Meeting, vault: NotebookVault, to url: URL) async throws {
        var files: [RenderedTrack] = []
        defer { files.forEach { $0.cleanUp() } }
        for track in note.tracks { files.append(try await resolved(note, track: track, vault: vault)) }
        let temp = URL.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        try mix(files.map(\.url), start: 0, duration: note.duration, to: temp)
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }
}
