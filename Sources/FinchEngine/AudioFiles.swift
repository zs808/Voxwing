import AVFoundation
import Foundation

public enum AudioFiles {
    public enum Failure: LocalizedError {
        case noTrack, conversion, invalidLength, format
        public var errorDescription: String? {
            switch self {
            case .noTrack: String(localized: "No readable audio track was found in the selected file.")
            case .conversion: String(localized: "The recording could not be decoded. Try a WAV, M4A, MP3 or MOV file.")
            case .invalidLength: String(localized: "The clip has no playable audio.")
            case .format: String(localized: "This track could not be mixed. Import the original file again.")
            }
        }
    }

    public static let rate = 16_000.0

    public static func duration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Convert audio or the audio tracks of a movie into the same representation
    /// as the live recorder. Only a bounded number of frames are held at once.
    public static func normalize(_ original: URL, to destination: URL) async throws -> Double {
        guard original.isFileURL, destination.isFileURL else { throw Failure.noTrack }
        let asset = AVURLAsset(url: original)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Failure.noTrack }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
        ])
        guard reader.canAdd(output) else { throw Failure.conversion }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        let writer = try writableFile(destination)
        var finished = false
        defer {
            writer.close()
            if !finished {
                reader.cancelReading()
                try? FileManager.default.removeItem(at: destination)
            }
        }
        var frames: Int64 = 0
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            let count = try sample.withUnsafeSampleBuffer { buffer -> Int in
                guard let block = buffer.dataBuffer, block.dataLength > 0 else { return 0 }
                let length = block.dataLength
                guard length.isMultiple(of: 2), length <= 16_000_000,
                      let pcm = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: UInt32(length / 2)),
                      let target = pcm.int16ChannelData?[0] else { throw Failure.conversion }
                pcm.frameLength = pcm.frameCapacity
                guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: target) == noErr
                else { throw Failure.conversion }
                try writer.write(from: pcm)
                return length / 2
            }
            frames += Int64(count)
        }
        guard frames > 0 else { throw Failure.noTrack }
        finished = true
        return Double(frames) / rate
    }

    static func writableFile(_ url: URL) throws -> AVAudioFile {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)
        else { throw Failure.format }
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return file
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    public static func ranges(duration: Double, maximum: Double = 600, extended: Bool = false) -> [Range<Double>] {
        guard duration.isFinite, duration > 0, duration <= 86_400 * 365, maximum.isFinite, maximum >= 1 else { return [] }
        let size = min(maximum, extended ? 900 : 600)
        return stride(from: 0.0, to: duration, by: size).map { $0..<min(duration, $0 + size) }
    }

    /// Sources are already synchronized at 16 kHz. A track ending early contributes
    /// silence rather than truncating the other side of a conversation.
    public static func mix(_ sources: [URL], start: Double, duration: Double, to target: URL) throws {
        guard start.isFinite, start >= 0, start < 1e9, duration.isFinite, duration > 0, duration < 1e9,
              !sources.isEmpty else { throw Failure.invalidLength }
        let offset = Int64((start * rate).rounded())
        let length = Int64((duration * rate).rounded())
        let files = try sources.map { try AVAudioFile(forReading: $0, commonFormat: .pcmFormatInt16, interleaved: false) }
        guard files.allSatisfy({ $0.processingFormat.sampleRate == rate && $0.processingFormat.channelCount == 1 })
        else { throw Failure.format }
        let actual = min(length, (files.map(\.length).max() ?? 0) - offset)
        guard actual > 0 else { throw Failure.invalidLength }
        for file in files { file.framePosition = min(offset, file.length) }
        let writer = try writableFile(target)
        var completed = false
        defer {
            writer.close()
            if !completed { try? FileManager.default.removeItem(at: target) }
        }
        let block: UInt32 = 8_192
        guard let mix = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: block),
              let dest = mix.int16ChannelData?[0] else { throw Failure.format }
        let scratch = try files.map { file in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: block)
            else { throw Failure.format }
            return buffer
        }
        var pending = actual
        while pending > 0 {
            try Task.checkCancellation()
            let n = UInt32(min(pending, Int64(block)))
            mix.frameLength = n
            dest.update(repeating: 0, count: Int(n))
            for (file, buffer) in zip(files, scratch) {
                var filled: UInt32 = 0
                while filled < n && file.framePosition < file.length {
                    // A short read can also occur before the end of the file.
                    try file.read(into: buffer, frameCount: n - filled)
                    guard buffer.frameLength > 0, let src = buffer.int16ChannelData?[0] else { throw Failure.format }
                    for i in 0..<Int(buffer.frameLength) {
                        let j = Int(filled) + i
                        dest[j] = Int16(clamping: Int(dest[j]) + Int(src[i]) / files.count)
                    }
                    filled += buffer.frameLength
                }
            }
            try writer.write(from: mix)
            pending -= Int64(n)
        }
        completed = true
    }
}
