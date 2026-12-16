import Foundation
import Testing
@testable import FinchAudio

struct DetectionTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    private let zoom = AudioApplication(bundleID: "us.zoom.xos", name: "Zoom", hasInput: true, hasOutput: true)

    @Test func groupsHelpersOnlyWithTheirHost() throws {
        let records = [
            AudioProcess(id: 1, pid: 51, bundleID: "com.google.Chrome.helper", name: "Google Chrome Helper",
                         hasInput: true, hasOutput: false),
            AudioProcess(id: 2, pid: 52, bundleID: "com.google.Chrome", name: "Google Chrome",
                         hasInput: false, hasOutput: true),
            AudioProcess(id: 3, pid: 53, bundleID: "com.google.Chrome.beta.helper", name: "Google Chrome Beta Helper",
                         hasInput: false, hasOutput: true),
            AudioProcess(id: 4, pid: 54, bundleID: "com.apple.audio.coreaudiod", name: "coreaudiod",
                         hasInput: true, hasOutput: true),
            AudioProcess(id: 5, pid: 55, bundleID: "com.example.myrecorder", name: "Recorder",
                         hasInput: true, hasOutput: true)
        ]
        let apps = AudioDiscovery.group(records, excludingPID: 55)
        #expect(apps.count == 2)
        let chrome = try #require(apps.first { $0.id == "com.google.Chrome" })
        #expect(chrome.name == "Google Chrome")
        #expect(chrome.hasInput && chrome.hasOutput)
        #expect(chrome.isCallApp)
        #expect(chrome.processIDs == [1, 2])
    }

    @Test func debouncesAndSuppressesUntilIdle() {
        var detector = CallDetector(startDelay: 3, endDelay: 6)
        func at(_ seconds: Double, _ applications: [AudioApplication]) -> [CallEvent] {
            detector.update(applications, now: epoch.addingTimeInterval(seconds))
        }
        #expect(at(0, [zoom]) == [])
        #expect(at(1, []) == [])
        #expect(at(2, [zoom]) == [])
        #expect(at(4, [zoom]) == [])
        #expect(at(5, [zoom]) == [.started(zoom)])
        detector.dismiss(zoom.id)
        #expect(at(7, []) == [])
        #expect(at(10, [zoom]) == [])
        #expect(at(14, [zoom]) == [])
        #expect(at(15, []) == [])
        #expect(at(21, []) == [.ended(zoom)])
        #expect(at(22, [zoom]) == [])
        #expect(at(25, [zoom]) == [.started(zoom)])
    }

    @Test func excludesPlaybackDictationAndUnknownAppsByDefault() {
        let audioEditor = AudioApplication(bundleID: "org.example.editor", name: "Editor", hasInput: true, hasOutput: true)
        let dictation = AudioApplication(bundleID: "com.apple.DictationIM", name: "Dictation", hasInput: true, hasOutput: true)
        let playback = AudioApplication(bundleID: "com.apple.Safari", name: "Safari", hasInput: false, hasOutput: true)
        let recording = AudioApplication(bundleID: "com.google.Chrome", name: "Chrome", hasInput: true, hasOutput: false)
        let apps = [audioEditor, dictation, playback, recording, zoom]
        var strict = CallDetector(startDelay: 0)
        #expect(strict.update(apps, excluding: ["US.ZOOM.XOS"], now: epoch) == [])
        #expect(strict.update(apps, now: epoch.addingTimeInterval(10)) == [])
        var permissive = CallDetector(startDelay: 0, includeUnknownApps: true)
        #expect(permissive.update(apps, excluding: [zoom.id], now: epoch) == [.started(audioEditor)])
    }

    @Test func aManualRecordingBeforeDebounceStillReceivesAnEnd() {
        var detector = CallDetector()
        #expect(detector.update([zoom], now: epoch).isEmpty)
        detector.dismiss(zoom.id)
        #expect(detector.update([zoom], now: epoch.addingTimeInterval(4)).isEmpty)
        #expect(detector.update([], now: epoch.addingTimeInterval(5)).isEmpty)
        #expect(detector.update([], now: epoch.addingTimeInterval(20)) == [.ended(zoom)])
    }

    @Test func appSelectionOutlivesExclusionsButNeverBypassesActivity() {
        var detector = CallDetector()
        let other = AudioApplication(bundleID: "com.example.chat", name: "Chat", hasInput: true, hasOutput: true)
        let idle = AudioApplication(bundleID: other.id, name: other.name, hasInput: false, hasOutput: true)
        detector.follow(other, now: epoch)
        #expect(detector.update([other], excluding: [other.id], now: epoch.addingTimeInterval(10)).isEmpty)
        #expect(CallDetector.activeCall(other, among: [zoom, idle]) == nil)
        #expect(detector.update([idle], now: epoch.addingTimeInterval(15)).isEmpty)
        #expect(detector.update([idle], now: epoch.addingTimeInterval(30)) == [.ended(other)])
    }

    @Test func deferredOffersPreserveDecisionsAndRequireAnOngoingCall() {
        var detector = CallDetector()
        #expect(detector.update([zoom], canOffer: false, now: epoch).isEmpty)
        #expect(detector.update([zoom], canOffer: false, now: epoch.addingTimeInterval(5)).isEmpty)
        #expect(detector.update([zoom], now: epoch.addingTimeInterval(6)) == [.started(zoom)])
        detector.dismiss(zoom.id)
        detector.includeUnknownApps = true
        #expect(detector.update([zoom], now: epoch.addingTimeInterval(16)).isEmpty)
        _ = detector.update([], now: epoch.addingTimeInterval(18))
        #expect(detector.update([], now: epoch.addingTimeInterval(33)) == [.ended(zoom)])
        _ = detector.update([zoom], canOffer: false, now: epoch.addingTimeInterval(35))
        #expect(detector.update([], now: epoch.addingTimeInterval(41)).isEmpty)
    }

    @Test func aSimilarBundleNameAloneDoesNotGrantAccessToAnUnrelatedApp() throws {
        let records = [
            AudioProcess(id: 1, pid: 1, bundleID: "org.example.editor", name: "Editor",
                         hasInput: true, hasOutput: false),
            AudioProcess(id: 2, pid: 2, bundleID: "org.example.editor.helper.music", name: "Music",
                         hasInput: false, hasOutput: true),
            AudioProcess(id: 3, pid: 3, bundleID: "org.example.shared.AudioAgent", name: "Editor",
                         hasInput: false, hasOutput: true, enclosingAppID: "org.example.editor")
        ]
        let apps = AudioDiscovery.group(records, excludingPID: 99)
        let editor = try #require(apps.first { $0.id == "org.example.editor" })
        #expect(editor.processIDs == [1, 3])
        #expect(editor.hasInput && editor.hasOutput)
    }
}

extension DetectionTests {
    @Test(arguments: ["com.tencent.meeting", "com.electron.lark", "com.alibaba.DingTalkMac",
                      "com.tencent.WeWorkMac", "com.tencent.xinWeChat"])
    func domesticCallApps(id: String) throws {
        let apps = AudioDiscovery.group([
            AudioProcess(id: 1, pid: 1, bundleID: id, name: "App", hasInput: false, hasOutput: true),
            AudioProcess(id: 2, pid: 2, bundleID: id + ".helper", name: "Helper", hasInput: true, hasOutput: false)
        ], excludingPID: 3)
        let app = try #require(apps.first)
        #expect(apps.count == 1 && app.isCallApp)
        var detector = CallDetector()
        #expect(detector.update(apps, now: epoch).isEmpty)
        #expect(detector.update(apps, now: epoch.addingTimeInterval(3)) == [.started(app)])
        #expect(!AudioApplication.legacyCallApps.contains(id.lowercased()))
    }

    @Test func updatingCustomAppsKeepsTrackingAnOngoingCall() {
        var detector = CallDetector(startDelay: 0, endDelay: 0)
        let audio = AudioApplication(bundleID: "org.Test.Call", name: "Custom", hasInput: true, hasOutput: true)
        #expect(detector.update([audio]).isEmpty)
        detector.setAdditionalApps(["org.test.call"])
        #expect(detector.update([audio]) == [.started(audio)])
        detector.setAdditionalApps([])
        #expect(detector.update([audio]).isEmpty)
        #expect(detector.update([]) == [.ended(audio)])
        #expect(detector.update([audio]).isEmpty)
    }
}
