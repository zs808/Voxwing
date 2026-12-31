import Foundation

public enum CallEvent: Equatable, Sendable {
    case started(AudioApplication)
    case ended(AudioApplication)
}

/// Feed snapshots periodically. Detection is a heuristic, never permission to start a recording.
public struct CallDetector: Sendable {
    private struct Observation: Sendable {
        var application: AudioApplication
        var firstSeen: Date
        var idleSince: Date?
        var announced = false
        var suppressed = false
    }

    private let startDelay: TimeInterval
    private let endDelay: TimeInterval
    private var additionalApps: Set<String>

    public mutating func setAdditionalApps(_ ids: Set<String>) {
        additionalApps = Set(ids.map { $0.lowercased() })
    }
    public var includeUnknownApps: Bool
    private var observed: [String: Observation] = [:]

    public init(startDelay: TimeInterval = 3, endDelay: TimeInterval = 15,
                additionalApps: Set<String> = [], includeUnknownApps: Bool = false) {
        self.startDelay = max(0, startDelay)
        self.endDelay = max(0, endDelay)
        self.additionalApps = Set(additionalApps.map { $0.lowercased() })
        self.includeUnknownApps = includeUnknownApps
    }

    /// Prevent a second prompt for this call, including through brief interruptions.
    public mutating func dismiss(_ bundleID: String) {
        let key = bundleID.lowercased()
        observed[key]?.suppressed = true
        observed[key]?.announced = true
    }

    /// A user can start recording before debounce completes or choose an
    /// unrecognized application. Either way, its end must still be observed.
    public mutating func follow(_ app: AudioApplication, now: Date = Date()) {
        let key = app.bundleID.lowercased()
        observed[key] = Observation(application: app, firstSeen: now, announced: true, suppressed: true)
    }

    public static func activeCall(_ selected: AudioApplication, among apps: [AudioApplication]) -> AudioApplication? {
        apps.first { $0.id.caseInsensitiveCompare(selected.id) == .orderedSame && $0.hasInput && $0.hasOutput }
    }

    /// Update the end timer for this call alone, without discovering new calls
    /// or changing the state of prompts for any other application.
    public mutating func followedCallEnded(_ app: AudioApplication, active: Bool, now: Date = Date()) -> Bool {
        let key = app.bundleID.lowercased()
        guard observed[key]?.announced == true else { return false }
        if active {
            observed[key]?.idleSince = nil
            return false
        }
        return observeIdle(key, now: now) != nil
    }

    private mutating func observeIdle(_ key: String, now: Date) -> CallEvent? {
        guard var observation = observed[key] else { return nil }
        let idleSince = observation.idleSince ?? now
        if (!observation.announced && !observation.suppressed) || now.timeIntervalSince(idleSince) >= endDelay {
            observed[key] = nil
            return observation.announced ? .ended(observation.application) : nil
        }
        observation.idleSince = idleSince
        observed[key] = observation
        return nil
    }

    public mutating func update(_ applications: [AudioApplication], excluding: Set<String> = [],
                                canOffer: Bool = true, now: Date = Date()) -> [CallEvent] {
        let excluded = Set(excluding.map { $0.lowercased() })
        var active: Set<String> = []
        var events: [CallEvent] = []
        for app in applications {
            let key = app.bundleID.lowercased()
            guard app.hasInput, app.hasOutput, AudioApplication.canAppear(key),
                  includeUnknownApps || app.isCallApp || additionalApps.contains(key) || observed[key]?.announced == true
            else { continue }
            active.insert(key)
            var observation = observed[key] ?? Observation(application: app, firstSeen: now)
            observation.idleSince = nil
            observation.application = app
            if excluded.contains(key) { observation.suppressed = true }
            if canOffer && !observation.announced && !observation.suppressed,
               !events.contains(where: { if case .started = $0 { return true }; return false }),
               now.timeIntervalSince(observation.firstSeen) >= startDelay {
                observation.announced = true
                events.append(.started(app))
            }
            observed[key] = observation
        }
        for key in observed.keys.sorted() where !active.contains(key) {
            if let event = observeIdle(key, now: now) { events.append(event) }
        }
        return events
    }
}
