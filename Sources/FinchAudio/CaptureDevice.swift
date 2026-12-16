import CoreAudio
import Foundation

/// The real-time boundary. Test devices publish only synthetic packets into the same ring.
protocol CaptureDevice: AnyObject {
    var ring: AudioPacketRing { get }
    func start() throws -> Double
    func checkHealth() throws
    func stop() -> [String]
}

final class CoreAudioDevice: CaptureDevice {
    let ring: AudioPacketRing
    private let source: AudioSource
    private let device: AudioHardwareDevice
    private let tap: SystemTap?
    private var callback: AudioDeviceIOProcID?
    private var started = false
    private var sampleRate: Double?

    init(source: AudioSource, target: AudioTarget) throws {
        self.source = source
        switch source {
        case .microphone:
            guard let input = try AudioHardwareSystem.shared.defaultInputDevice else {
                throw RecordingError.unavailable(.microphone, String(localized: "No input device is connected."))
            }
            tap = nil
            device = input
        case .system:
            // macOS prompts for audio capture on first use of the tap. There is no
            // public preflight for this grant. A screen recording grant is unnecessary.
            guard Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") != nil else {
                throw RecordingError.unavailable(.system, String(localized: "Launch the installed app to request audio access."))
            }
            let systemTap = try SystemTap(target: target)
            tap = systemTap
            device = systemTap.device
        }
        let frameSize = (try? device.bufferFrameSize) ?? 4096
        ring = AudioPacketRing(maximumFrames: min(16_384, max(4096, frameSize)))
    }

    func start() throws -> Double {
        let packets = ring
        let status = AudioDeviceCreateIOProcIDWithBlock(&callback, device.id, nil) { @Sendable _, input, time, _, _ in
            let stamp = time.pointee
            guard stamp.mFlags.contains(.hostTimeValid), stamp.mHostTime > 0 else { return }
            packets.push(input, hostTime: stamp.mHostTime)
        }
        guard status == noErr, let callback else { throw AudioHardwareError(status) }
        try device.start(IOProcID: callback)
        started = true
        // Check the virtual format after the device starts. Bluetooth headsets can
        // switch profiles when the microphone first opens.
        let rate = try inputRate()
        sampleRate = rate
        return rate
    }

    func checkHealth() throws {
        guard try device.isAlive, try inputRate() == sampleRate else {
            throw RecordingError.unavailable(source, String(localized: "The device disconnected or changed its audio format."))
        }
        if source == .microphone, try AudioHardwareSystem.shared.defaultInputDevice?.id != device.id {
            throw RecordingError.unavailable(source, String(localized: "The selected input device changed during recording."))
        }
        try tap?.refresh()
    }

    private func inputRate() throws -> Double {
        let inputs = try device.streams.filter { try $0.direction == .input }
        guard let first = inputs.first else { throw TrackError.unsupportedFormat }
        let rate = try first.virtualFormat.mSampleRate
        for input in inputs {
            let format = try input.virtualFormat
            let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  format.mBitsPerChannel == 32, format.mSampleRate == rate,
                  format.mBytesPerFrame == (planar ? 1 : format.mChannelsPerFrame) * 4
            else { throw TrackError.unsupportedFormat }
        }
        return rate
    }

    func stop() -> [String] {
        ring.suspend()
        var warnings: [String] = []
        if let callback {
            if started {
                do { try device.stop(IOProcID: callback) }
                catch { warnings.append(String(format: String(localized: "Could not stop the %@ device. %@"), "\(source.rawValue)", "\(error.localizedDescription)")) }
                started = false
            }
            let status = AudioDeviceDestroyIOProcID(device.id, callback)
            if status != noErr { warnings.append(String(format: String(localized: "Could not release the %@ input (%@)."), "\(source.rawValue)", "\(status)")) }
            self.callback = nil
        }
        warnings += tap?.close() ?? []
        return warnings
    }

    deinit { _ = stop() }
}
