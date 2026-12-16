import FinchEngine
import Foundation
import Testing
@testable import Voxwing

@MainActor struct RecordingAllowlistTests {
    @Test func requiresExactSelectionAndHonorsRevocation() {
        var prefs = Preferences()
        prefs.finishedSetup = true
        prefs.includeUnknown = true
        prefs.autoStart = true
        #expect(!prefs.allowsAutomaticRecording("us.zoom.xos"))
        prefs.automaticApps.insert(" org.Example.Call ")
        #expect(prefs.allowsAutomaticRecording("org.example.call"))
        #expect(!prefs.allowsAutomaticRecording("org.example.call.helper"))
        prefs.ignoreApps = "ORG.EXAMPLE.CALL"
        #expect(!prefs.allowsAutomaticRecording("org.example.call"))
        prefs.ignoreApps = ""
        prefs.autoStart = false
        #expect(!prefs.allowsAutomaticRecording("org.example.call"))
        prefs.autoStart = true
        prefs.automaticApps = []
        #expect(!prefs.allowsAutomaticRecording("org.example.call"))
    }

    @Test(arguments: [true, false])
    func migrationAndExplicitEmptyList(enabled: Bool) throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = try NotebookVault(directory: home, key: .init(size: .bits256))
        var old = Preferences()
        old.autoStart = enabled
        old.finishedSetup = true
        let data = try JSONEncoder().encode(old)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "allowedRecordingIDs")
        try vault.saveSettings(JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: json)))
        var migrated = try Preferences.read(from: vault)
        #expect(migrated.automaticApps == (enabled ? AudioApplication.legacyCallApps : []))
        #expect(!migrated.allowsAutomaticRecording("com.tencent.meeting"))
        migrated.automaticApps = []
        try migrated.save(to: vault)
        #expect(try Preferences.read(from: vault).automaticApps.isEmpty)
    }
}
