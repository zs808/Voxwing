import AppKit
import FinchEngine
import SwiftUI

@main
struct VoxwingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = Workspace()

    var body: some Scene {
        Window(Product.name, id: "library") {
            LibraryWindow(app: app)
                .onAppear { delegate.owner = app }
                .onOpenURL { url in
                    guard url.isFileURL, !app.demo else { return }
                    app.bootstrap()
                    app.importURLs([url])
                }
                .preferredColorScheme(app.preferences.theme.scheme)
        }
        .defaultSize(width: 1120, height: 790)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(String(localized: "New Recording…")) { app.setupRecording() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button(String(localized: "New Note")) { app.activate(); app.newNote() }.keyboardShortcut("n")
                Button(String(localized: "Import…")) { app.importPanel() }.keyboardShortcut("o")
                Button(String(localized: "Import Transcript…")) { app.present(.importTranscript) }.keyboardShortcut("v", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                Button(String(localized: "Settings…")) { app.present(.settings(.general)) }.keyboardShortcut(",")
            }
            CommandMenu(String(localized: "Recording")) {
                Button(app.session?.phase == .paused ? String(localized: "Resume") : String(localized: "Pause")) { app.pauseRecording() }
                    .keyboardShortcut("p", modifiers: [.command, .shift]).disabled(app.session?.canControl != true)
                Button(String(localized: "Bookmark Last 30 Seconds")) { app.bookmarkRecent() }
                    .keyboardShortcut("b", modifiers: [.command, .shift]).disabled(app.session?.canControl != true)
                Button(String(localized: "Mute or Unmute Microphone")) { app.muteRecording() }.disabled(app.session?.microphone != true)
                Divider()
                Button(String(localized: "Stop Recording")) { app.stopRecording() }.disabled(app.session == nil)
            }
            CommandGroup(replacing: .help) {
                Link(String(localized: "Voxwing Help"), destination: Product.repository)
                Button(String(localized: "Show Example Meeting")) { app.activate(); app.addExample() }
            }
        }

        MenuBarExtra {
            MenuPanel(app: app).preferredColorScheme(app.preferences.theme.scheme)
        } label: {
            if let live = app.session {
                Label(ClockText.time(live.elapsed), systemImage: live.phase == .paused ? "pause.circle" : "record.circle.fill")
            } else {
                Label("Voxwing", systemImage: "bird.fill")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

extension DisplayTheme {
    var scheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var owner: Workspace?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(self, selector: #selector(locked), name: event, object: nil)
        }
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(unlocked), name: event, object: nil)
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(locked), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(unlocked), name: .init("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func locked(_ event: Notification) {
        owner?.sessionGate.receive(event.name)
        owner?.prepareForSleep()
    }
    @objc private func unlocked(_ event: Notification) { owner?.sessionGate.receive(event.name) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let owner else { return .terminateNow }
        guard let session = owner.session else { return confirmSave(owner) ? .terminateNow : .terminateCancel }
        owner.stopRecording(analyze: false)
        Task {
            await session.ending?.value
            sender.reply(toApplicationShouldTerminate: self.confirmSave(owner))
        }
        return .terminateLater
    }

    private func confirmSave(_ workspace: Workspace) -> Bool {
        while !workspace.flushPendingChanges() {
            let alert = NSAlert()
            alert.messageText = String(localized: "Some changes could not be saved.")
            alert.informativeText = String(localized: "Retry saving or cancel quitting to keep your changes.")
            alert.addButton(withTitle: String(localized: "Retry"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() != .alertFirstButtonReturn { return false }
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { owner?.shutdown() }
}
