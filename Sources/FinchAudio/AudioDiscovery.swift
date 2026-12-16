import AppKit
import CoreAudio
import Foundation

/// A point-in-time Core Audio process. Its object ID is only valid for this process lifetime.
public struct AudioProcess: Sendable, Identifiable, Equatable {
    public let id: AudioObjectID
    public let pid: pid_t
    public let bundleID: String
    public let name: String
    public let hasInput: Bool
    public let hasOutput: Bool
    let enclosingAppID: String?

    init(id: AudioObjectID, pid: pid_t, bundleID: String, name: String, hasInput: Bool,
         hasOutput: Bool, enclosingAppID: String? = nil) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.hasInput = hasInput
        self.hasOutput = hasOutput
        self.enclosingAppID = enclosingAppID
    }

    public var applicationID: String {
        if let enclosingAppID { return enclosingAppID }
        // Some Chromium audio utility processes have no NSRunningApplication.
        // Restrict this fallback to known hosts. An arbitrary ".helper" suffix
        // is not evidence that an independent app belongs to the selected one.
        if let suffix = bundleID.range(of: ".helper", options: .caseInsensitive),
           suffix.upperBound == bundleID.endIndex || bundleID[suffix.upperBound] == "." {
            let host = String(bundleID[..<suffix.lowerBound])
            if AudioApplication.callApps.contains(host.lowercased()) { return host }
        }
        switch bundleID.lowercased() {
        case "us.zoom.xos.caphost", "us.zoom.caphost", "us.zoom.xos.zptapp":
            return "us.zoom.xos"
        case "com.microsoft.teams2.notificationcenter": return "com.microsoft.teams2"
        default: return bundleID
        }
    }
}

public struct AudioApplication: Identifiable, Hashable, Sendable {
    public var id: String { bundleID }
    public let bundleID: String
    public let name: String
    public let hasInput: Bool
    public let hasOutput: Bool
    public var isCallApp: Bool { Self.callApps.contains(bundleID.lowercased()) }
    var processIDs: [AudioObjectID] = []

    public init(bundleID: String, name: String, hasInput: Bool, hasOutput: Bool) {
        self.bundleID = bundleID
        self.name = name
        self.hasInput = hasInput
        self.hasOutput = hasOutput
    }

    static let callApps = legacyCallApps.union([
        "com.tencent.meeting", "com.electron.lark", "com.alibaba.dingtalkmac",
        "com.tencent.weworkmac", "com.tencent.xinwechat"
    ])

    /// Freeze the former automatic recording scope for users who already opted in.
    public static let legacyCallApps: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams", "com.microsoft.teams2", "com.microsoft.skypeforbusiness",
        "com.apple.facetime", "com.cisco.webexmeetingsapp", "com.cisco.webex2", "com.cisco.spark",
        "com.tinyspeck.slackmacgap", "com.hnc.discord", "com.hnc.discordptb", "com.hnc.discordcanary",
        "net.whatsapp.whatsapp", "com.whatsapp.whatsapp", "org.whispersystems.signal-desktop",
        "ru.keepcoder.telegram", "org.telegram.desktop", "com.facebook.archon", "com.skype.skype",
        "com.ringcentral.glip", "com.amazon.chime", "com.logmein.gotomeeting",
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.google.chrome.beta",
        "com.google.chrome.canary", "org.chromium.chromium", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.browser", "company.thebrowser.dia",
        "com.vivaldi.vivaldi", "com.operasoftware.opera", "app.zen-browser.zen"
    ]

    static func canAppear(_ id: String) -> Bool {
        let id = id.lowercased()
        guard !id.isEmpty, id != Bundle.main.bundleIdentifier?.lowercased() else { return false }
        let services = [
            "com.apple.audio.", "com.apple.speech.", "com.apple.dictation", "com.apple.siri",
            "com.apple.assistant", "com.apple.accessibility.", "com.apple.voicecontrol",
            "com.apple.coreaudiod", "com.apple.audioanalyticsd", "com.apple.windowserver",
            "com.apple.systemuiserver", "com.apple.avconferenced", "com.apple.controlcenter",
            "com.apple.webkit.", "com.apple.callservicesd", "com.apple.coreaudio."
        ]
        return !services.contains(where: id.hasPrefix)
    }
}

public enum AudioDiscovery {
    /// Reads activity flags only. No device or tap is opened by discovery.
    public static func processes() throws -> [AudioProcess] {
        try AudioHardwareSystem.shared.processes.compactMap { process in
            // A process may disappear between enumeration and reading its properties.
            guard let pid = try? process.pid, pid > 0 else { return nil }
            let app = NSRunningApplication(processIdentifier: pid)
            guard let id = (try? process.bundleID) ?? app?.bundleIdentifier, !id.isEmpty else { return nil }
            let parent = enclosingApp(of: app?.bundleURL)
            let name = (parent?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (parent?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? app?.localizedName ?? id
            return AudioProcess(
                id: process.id, pid: pid, bundleID: id, name: name,
                hasInput: (try? process.isRunningInput) ?? false,
                hasOutput: (try? process.isRunningOutput) ?? false,
                enclosingAppID: parent?.bundleIdentifier
            )
        }
    }

    public static func applications() throws -> [AudioApplication] {
        group(try processes(), excludingPID: getpid())
    }

    static func group(_ processes: [AudioProcess], excludingPID: pid_t) -> [AudioApplication] {
        let candidates = processes.filter { $0.pid != excludingPID && AudioApplication.canAppear($0.applicationID) }
        let groups = Dictionary(grouping: candidates) { $0.applicationID.lowercased() }
        return groups.compactMap { id, members -> AudioApplication? in
            guard let host = members.first(where: { $0.bundleID.lowercased() == id }) ?? members.first else { return nil }
            var app = AudioApplication(
                bundleID: host.applicationID,
                name: host.name.replacingOccurrences(of: #" Helper( \(.*\))?$"#, with: "", options: .regularExpression),
                hasInput: members.contains(where: \.hasInput), hasOutput: members.contains(where: \.hasOutput)
            )
            app.processIDs = members.map(\.id).sorted()
            return app
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func enclosingApp(of url: URL?) -> Bundle? {
        guard let url else { return nil }
        let components = url.pathComponents
        guard let index = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }),
              index < components.count - 1 else { return nil }
        return Bundle(path: NSString.path(withComponents: Array(components.prefix(through: index))))
    }
}
