import AppKit
import CoreGraphics

/// Power, active login session and screen authentication are independent.
/// Missing or inconclusive console state never authorizes a background action.
struct SessionGate {
    private let consoleReady: () -> Bool
    var sleeping = false
    var signedOutOfConsole = false
    var screenLock = false

    init(consoleReady: @escaping () -> Bool = {
        Self.canUseConsole(CGSessionCopyCurrentDictionary() as? [String: Any])
    }) {
        self.consoleReady = consoleReady
    }

    static func canUseConsole(_ state: [String: Any]?) -> Bool {
        guard let state, state["kCGSSessionOnConsoleKey"] as? Bool == true,
              state["kCGSessionLoginDoneKey"] as? Bool == true else { return false }
        return state["CGSSessionScreenIsLocked"] as? Bool != true
    }

    var blocked: Bool {
        sleeping || signedOutOfConsole || screenLock || !consoleReady()
    }

    enum Action { case protect, suspend, none }

    @discardableResult
    mutating func receive(_ name: Notification.Name) -> Action {
        switch name {
        case NSWorkspace.willSleepNotification:
            sleeping = true
            return .suspend
        case NSWorkspace.didWakeNotification: sleeping = false
        case NSWorkspace.sessionDidResignActiveNotification:
            signedOutOfConsole = true
            return .suspend
        case NSWorkspace.sessionDidBecomeActiveNotification: signedOutOfConsole = false
        case .init("com.apple.screenIsLocked"):
            screenLock = true
            return .protect
        case .init("com.apple.screenIsUnlocked"): screenLock = false
        default: break
        }
        return .none
    }
}
