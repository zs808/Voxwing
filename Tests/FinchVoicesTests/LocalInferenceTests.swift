import AVFoundation
import FinchVoices
import Foundation
import Testing

/// This opt-in test only uses models that are already installed.
struct LocalInferenceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_SAMPLE_TEST"] == "local"))
    func shortIndependentSamples() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "sample.wav")
        _ = try makeRecording([
            ("Samantha", "Friday morning sounds good to me. I will send the updated calendar to everyone after this meeting. Thank you for your time.")
        ], at: url)
        let engine = VoiceEngine()
        let samples = try await engine.voiceSamples(url, ranges: [0..<5, 0..<1, 0..<10])
        #expect(samples.count == 3)
        #expect(samples[0]?.count == 256)
        #expect(samples[1] == nil)
        #expect(samples[2]?.count == 256)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXWING_VOICE_FIXTURE"] == "local"))
    func englishFrenchMeeting() async throws {
        let engine = VoiceEngine()
        for model in [VoiceModel.speakers, .parakeet] { try #require(await engine.isInstalled(model)) }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = [
            ("Samantha", "Welcome to the meeting. We need to review the calendar and confirm the budget for next week. Can everyone hear me clearly?"),
            ("Thomas", "Bonjour à toute l'équipe. Je propose de commencer vendredi matin à neuf heures. Nous avons beaucoup de travail cette semaine."),
            ("Samantha", "Friday morning sounds good to me. I will send the updated calendar to everyone after this meeting. Thank you for your time."),
            ("Thomas", "Merci beaucoup pour cette réunion. Nous avons bien avancé et je vais préparer le compte rendu avant vendredi."),
        ]
        let recording = root.appending(path: "meeting.wav")
        let probes = try makeRecording(script, at: recording)
        let result = try await engine.diarize(recording)
        let ids = result.attribute(probes).map(\.speakerID)
        print("Detected \(result.speakers.count) voices and \(result.turns.count) turns, midpoint IDs \(ids)")
        #expect(ids == [1, 2, 1, 2])
        let first = try #require(result.speakers.first { $0.id == 1 }?.embedding)
        let second = try #require(result.speakers.first { $0.id == 2 }?.embedding)
        let firstTurn = try #require(result.turns.first)
        let saved = VoiceText(start: firstTurn.start, end: firstTurn.end, text: "Saved phrase")
        #expect(result.enrollmentVector(for: [saved]) == first)
        let alice = VoiceProfile(id: UUID(), embedding: first)
        let bob = VoiceProfile(id: UUID(), embedding: second)
        let heldOut = root.appending(path: "held-out.wav")
        _ = try makeRecording([
            ("Thomas", "Le prochain train pour Marseille va bientôt partir. Les voyageurs peuvent se rendre sur le quai numéro quatre."),
            ("Samantha", "There is a small library around the corner from the garden. We could visit after lunch and borrow a few books."),
        ], at: heldOut)
        let followUp = try await engine.diarize(heldOut, profiles: [alice, bob])
        print("Held-out cosine scores \(followUp.speakers.map(\.similarity))")
        #expect(followUp.speakers.map(\.profileID) == [bob.id, alice.id])

        let words = try await engine.transcribe(recording)
        let lines = VoiceLine.grouped(result.attribute(words))
        let text = words.map(\.text).joined(separator: " ").lowercased()
        print("Synthetic bilingual transcription (\(words.count) words, \(lines.count) lines): \(text)")
        #expect(text.contains("calendar"))
        #expect(text.contains("vendredi"))
        #expect(words.allSatisfy { $0.start.isFinite && $0.start >= 0 && $0.end >= $0.start })
        #expect(lines.contains { $0.speakerID == 1 && $0.text.lowercased().contains("calendar") })
        #expect(lines.contains { $0.speakerID == 2 && $0.text.lowercased().contains("vendredi") })
    }

    private func makeRecording(_ script: [(String, String)], at url: URL) throws -> [VoiceText] {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVNumberOfChannelsKey: 1, AVSampleRateKey: 16_000.0, AVLinearPCMBitDepthKey: 16,
        ]
        let output = try AVAudioFile(forWriting: url, settings: settings)
        defer { output.close() }
        var probes: [VoiceText] = []
        for (index, pair) in script.enumerated() {
            let clip = url.deletingLastPathComponent().appending(path: "\(index).wav")
            let say = Process()
            say.executableURL = URL(filePath: "/usr/bin/say")
            say.arguments = [
                "-v", pair.0, "-o", clip.path, "--file-format=WAVE", "--data-format=LEI16@16000", pair.1,
            ]
            try say.run()
            say.waitUntilExit()
            try #require(say.terminationStatus == 0)
            let input = try AVAudioFile(forReading: clip)
            let buffer = try #require(
                AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)))
            try input.read(into: buffer)
            let midpoint = (Double(output.framePosition) + Double(input.length) / 2) / 16_000
            probes.append(VoiceText(start: midpoint - 0.3, end: midpoint + 0.3, text: pair.0))
            try output.write(from: buffer)
        }
        return probes
    }
}
