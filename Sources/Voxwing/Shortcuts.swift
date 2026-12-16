import Carbon.HIToolbox
import Foundation

@MainActor
final class ShortcutController {
    private var references: [EventHotKeyRef] = []
    private var token: EventHandlerRef?
    private var action: ((UInt32) -> Void)?
    static let keys: [(UInt32, String, String)] = [
        (UInt32(kVK_ANSI_V), "V", String(localized: "Open Voxwing")),
        (UInt32(kVK_ANSI_R), "R", String(localized: "Set up or stop recording")),
        (UInt32(kVK_ANSI_P), "P", String(localized: "Pause or resume")),
        (UInt32(kVK_ANSI_B), "B", String(localized: "Bookmark the last 30 seconds")),
        (UInt32(kVK_ANSI_M), "M", String(localized: "Mute the recording microphone")),
    ]

    func start(_ action: @escaping (UInt32) -> Void) -> String? {
        stop()
        self.action = action
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let code = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard code == noErr, key.signature == 0x56585747 else { return OSStatus(eventNotHandledErr) }
            let target = Unmanaged<ShortcutController>.fromOpaque(user).takeUnretainedValue()
            let id = key.id
            MainActor.assumeIsolated { target.action?(id) }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &token)
        guard status == noErr else { return String(localized: "Could not register the keyboard handler.") }
        var failures: [String] = []
        for (i, entry) in Self.keys.enumerated() {
            let key = EventHotKeyID(signature: 0x56585747, id: UInt32(i))
            var ref: EventHotKeyRef?
            let code = RegisterEventHotKey(entry.0, UInt32(controlKey | optionKey), key, GetApplicationEventTarget(), 0, &ref)
            if code == noErr, let ref { references.append(ref) }
            else { failures.append("⌃⌥" + entry.1) }
        }
        return failures.isEmpty ? nil : String(localized: "Unavailable shortcuts: ") + failures.joined(separator: ", ")
    }

    func stop() {
        for ref in references { UnregisterEventHotKey(ref) }
        references.removeAll()
        if let token { RemoveEventHandler(token) }
        token = nil
        action = nil
    }
}
