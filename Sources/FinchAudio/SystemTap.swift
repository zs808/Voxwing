import CoreAudio
import Foundation

/// Resolve the app again at start, since object IDs from the picker may already have expired.
struct TapSelection: Equatable {
    let ids: [AudioObjectID]
    let excluding: Bool
    let excludedBundles: [String]

    init(target: AudioTarget, apps: [AudioApplication], ownID: AudioObjectID?, ownBundleID: String?) throws {
        switch target {
        case .none:
            throw RecordingError.noSource
        case .application(let app):
            let current = apps.first { $0.id.lowercased() == app.id.lowercased() }
            guard let current, !current.processIDs.isEmpty, !current.processIDs.contains(where: { $0 == ownID }) else {
                throw RecordingError.appUnavailable(app.name)
            }
            ids = current.processIDs
            excluding = false
            excludedBundles = []
        case .systemWide:
            ids = [ownID].compactMap { $0 }.filter { $0 != kAudioObjectUnknown }
            excluding = true
            excludedBundles = [ownBundleID].compactMap { $0 }.filter { !$0.isEmpty }
            guard !ids.isEmpty || !excludedBundles.isEmpty else { throw RecordingError.cannotExcludeSelf }
        }
    }

    static func resolve(_ target: AudioTarget) throws -> Self {
        let apps: [AudioApplication]
        if case .application = target {
            apps = try AudioDiscovery.applications()
        } else {
            apps = []
        }
        let ownID = try? AudioHardwareSystem.shared.process(for: getpid())?.id
        return try Self(target: target, apps: apps, ownID: ownID, ownBundleID: Bundle.main.bundleIdentifier)
    }

    func configuration() -> CATapDescription {
        let config = excluding ? CATapDescription(monoGlobalTapButExcludeProcesses: ids)
                               : CATapDescription(monoMixdownOfProcesses: ids)
        config.name = "Meeting audio"
        config.isPrivate = true
        config.isProcessRestoreEnabled = false
        config.muteBehavior = .unmuted
        if !excludedBundles.isEmpty { config.bundleIDs = excludedBundles }
        return config
    }
}

/// Owns a private tap-only aggregate. Adding a physical subdevice could capture an
/// unintended microphone on a headset that exposes both input and output streams.
final class SystemTap {
    private let system = AudioHardwareSystem.shared
    private let tap: AudioHardwareTap
    private let target: AudioTarget
    private var selection: TapSelection
    private var closed = false
    private var missingChecks = 0
    let device: AudioHardwareAggregateDevice

    init(target: AudioTarget) throws {
        self.target = target
        selection = try TapSelection.resolve(target)
        guard let tap = try system.makeProcessTap(description: selection.configuration()) else {
            throw RecordingError.unavailable(.system, String(localized: "The audio tap could not be created."))
        }
        self.tap = tap
        do {
            let aggregate = Self.aggregateConfiguration(tapUID: try tap.uid)
            guard let device = try system.makeAggregateDevice(description: aggregate) else {
                throw RecordingError.unavailable(.system, String(localized: "The recording device could not be created."))
            }
            self.device = device
        } catch {
            try? system.destroyProcessTap(tap)
            throw error
        }
    }

    static func aggregateConfiguration(tapUID: String) -> [String: Any] {
        let subTap: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: true
        ]
        return [
            kAudioAggregateDeviceNameKey: "Meeting audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // true makes AudioDeviceStart wait for the first tapped output.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [subTap]
        ]
    }

    /// Follow a browser's audio helper restart without trusting historical process IDs
    /// or shared bundle IDs belonging to helper processes from other applications.
    func refresh() throws {
        guard case .application = target else { return }
        do {
            let next = try TapSelection.resolve(target)
            if next != selection {
                let config = try tap.description
                config.processes = next.ids
                try tap.setDescription(config)
                selection = next
            }
            missingChecks = 0
        } catch RecordingError.appUnavailable(let name) {
            missingChecks += 1
            if missingChecks >= 5 { throw RecordingError.appUnavailable(name) }
        }
    }

    func close() -> [String] {
        guard !closed else { return [] }
        closed = true
        var warnings: [String] = []
        do { try system.destroyAggregateDevice(device) }
        catch { warnings.append(String(format: String(localized: "Could not remove the private recording device. %@"), "\(error.localizedDescription)")) }
        do { try system.destroyProcessTap(tap) }
        catch { warnings.append(String(format: String(localized: "Could not release the private audio tap. %@"), "\(error.localizedDescription)")) }
        return warnings
    }

    deinit { _ = close() }
}
