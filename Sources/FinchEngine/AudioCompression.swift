import AVFoundation
import Foundation

public enum AudioCompression {
    public static func reference(from track: URL, start: Double, duration: Double) throws -> Data {
        guard start.isFinite, start >= 0, duration.isFinite, duration >= 3 else { throw AudioFiles.Failure.invalidLength }
        let scratch = URL.temporaryDirectory.appending(path: "Voxwing-" + UUID().uuidString)
        try NotebookVault.makePrivate(scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let wav = scratch.appending(path: "reference.wav")
        try AudioFiles.mix([track], start: start, duration: min(duration, 6), to: wav)
        guard try AudioFiles.duration(wav) >= 3 else { throw AudioFiles.Failure.invalidLength }
        return try Data(contentsOf: mp3(wav, kbps: 32))
    }

    public static let rates = [24, 32, 48]
    public static let lame = ["/opt/homebrew/bin/lame", "/usr/local/bin/lame"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    /// Only called on closed, normalized tracks inside the meeting vault.
    @concurrent public static func archive(_ source: URL, kbps: Int, keepOriginal: Bool) async throws {
        guard rates.contains(kbps), source.pathExtension == "caf" else { throw AudioFiles.Failure.format }
        try Task.checkCancellation()
        let fm = FileManager.default
        let target = source.deletingPathExtension().appendingPathExtension("m4a")
        let temp = source.deletingPathExtension().appendingPathExtension("partial.m4a")
        guard !fm.fileExists(atPath: target.path), !fm.fileExists(atPath: temp.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        defer { try? fm.removeItem(at: temp) }
        let frames = try encode(source, to: temp, kbps: kbps)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        // Decode to EOF before replacing the only local copy.
        let check = try AVAudioFile(forReading: temp)
        guard check.processingFormat.sampleRate == AudioFiles.rate, check.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: check.processingFormat, frameCapacity: 8192)
        else { throw AudioFiles.Failure.conversion }
        var decoded: Int64 = 0
        while decoded < frames {
            try Task.checkCancellation()
            try check.read(into: buffer, frameCount: UInt32(min(8192, frames - decoded)))
            guard buffer.frameLength > 0 else { throw AudioFiles.Failure.conversion }
            decoded += Int64(buffer.frameLength)
        }
        guard check.length == frames, decoded == frames else { throw AudioFiles.Failure.conversion }
        try Task.checkCancellation()
        try fm.moveItem(at: temp, to: target)
        if !keepOriginal { try fm.removeItem(at: source) }
    }

    private static func encode(_ source: URL, to target: URL, kbps: Int) throws -> Int64 {
        let input = try AVAudioFile(forReading: source)
        guard input.length > 0, input.processingFormat.sampleRate == AudioFiles.rate,
              input.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 8192)
        else { throw AudioFiles.Failure.format }
        let output = try AVAudioFile(forWriting: target, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
            AVSampleRateKey: AudioFiles.rate, AVEncoderBitRateKey: kbps * 1000,
        ])
        defer { output.close() }
        var frames: Int64 = 0
        while frames < input.length {
            try Task.checkCancellation()
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { throw AudioFiles.Failure.conversion }
            try output.write(from: buffer)
            frames += Int64(buffer.frameLength)
        }
        return frames
    }

    /// The Codex audio protocol takes MP3 or WAV. Only encode bounded, private WAV clips.
    static func mp3(_ wav: URL, kbps: Int) throws -> URL {
        guard let lame, rates.contains(kbps), wav.pathExtension == "wav" else { throw AudioFiles.Failure.format }
        let url = wav.deletingLastPathComponent().appending(path: UUID().uuidString + ".mp3")
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: url) } }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lame)
        process.arguments = ["--silent", "--cbr", "-b", String(kbps), "-m", "m", "--resample", "16", wav.path, url.path]
        process.standardInput = FileHandle.nullDevice
        process.environment = [:]
        try Task.checkCancellation()
        try process.run()
        process.waitUntilExit()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw AudioFiles.Failure.conversion }
        let duration = try AudioFiles.duration(url)
        guard duration > 0, abs(duration - (try AudioFiles.duration(wav))) < 0.2
        else { throw AudioFiles.Failure.conversion }
        complete = true
        return url
    }
}
