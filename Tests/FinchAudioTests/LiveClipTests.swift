import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import FinchAudio

struct LiveClipTests {
    @Test func modelWindowCountsRecordedTimeAndDrainsOnlyTheRemainder() async throws {
        let fixture = RecordingFixture()
        defer { fixture.cleanUp() }
        let recorder = fixture.recorder()
        let output = Mutex<[RecordedClip]>([])
        try await recorder.start(folder: fixture.folder, target: .systemWide,
                                 clipSeconds: [.microphone: 20, .system: 20]) { clip in
            output.withLock { $0.append(clip) }
        }
        for i in 0..<470 {
            if i == 119 {
                await recorder.setPaused(true)
                fixture.advance(50)
                await recorder.setPaused(false)
            }
            fixture.send(mic: i < 200 ? 0.2 : 0, system: (90..<150).contains(i) ? 0 : 0.5)
            await recorder.tick()
            if i == 180 { #expect(output.withLock { $0.isEmpty }) }
            if i == 210 { #expect(output.withLock { $0.count } == 2) }
        }
        #expect(output.withLock { $0.count } == 3)
        let result = await recorder.stop()
        #expect(abs(result.duration - 47) < 0.01)
        let system = output.withLock { $0.filter { $0.source == .system } }
        #expect(system.map(\.start) == [0, 20, 40])
        #expect(system.map(\.duration) == [20, 20, 7])
        #expect(output.withLock { $0.filter { $0.source == .microphone }.count } == 1)
    }

    @Test func aFractionalWindowSplitsInsideBlocksAndSkipsSilentIntervals() throws {
        let output = Mutex<[RecordedClip]>([])
        let collector = ClipAccumulator(source: .system, seconds: 1.05) { clip in
            output.withLock { $0.append(clip) }
        }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: false))
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 50_400))
        block.frameLength = 50_400
        let samples = try #require(block.int16ChannelData?[0])
        for i in 0..<50_400 { samples[i] = i < 16_800 ? 111 : i < 33_600 ? 0 : 222 }
        collector.append(block, frame: 0)
        collector.flush()
        let clips = output.withLock { $0 }
        #expect(clips.map(\.start) == [0, 2.1])
        #expect(clips.map(\.duration) == [1.05, 1.05])
        #expect(clips.last?.wav.dropFirst(44).first == 222)
    }

    @Test func modelClipsHaveTheSavedClockAndNeverIncludePausedOrMutedVoice() async throws {
        let fixture = RecordingFixture()
        defer { fixture.cleanUp() }
        let recorder = fixture.recorder()
        let output = Mutex<[RecordedClip]>([])
        try await recorder.start(folder: fixture.folder, target: .systemWide, clips: { clip in
            output.withLock { $0.append(clip) }
        })
        for _ in 0..<90 {
            fixture.send(mic: 0.25, system: 0.5)
            await recorder.tick()
        }
        await recorder.setPaused(true)
        fixture.send(mic: -1, system: -1)
        fixture.advance(10)
        await recorder.setPaused(false)
        await recorder.setMicrophoneMuted(true)
        for _ in 0..<10 {
            fixture.send(mic: -1, system: 0)
            await recorder.tick()
        }
        let duringCall = output.withLock { $0 }
        #expect(duringCall.count == 2)
        for _ in 0..<160 {
            fixture.send(mic: -1, system: 0.5)
            await recorder.tick()
        }
        let result = await recorder.stop()
        #expect(abs(result.duration - 26) < 0.01)
        let clips = output.withLock { $0 }
        let microphone = clips.filter { $0.source == .microphone }
        #expect(microphone.count == 1)
        #expect(clips.filter { $0.source == .system }.count == 3)
        for source in AudioSource.allCases {
            let input = try AVAudioFile(forReading: try #require(result.files[source]), commonFormat: .pcmFormatInt16, interleaved: false)
            for clip in clips.filter({ $0.source == source }) {
                #expect(clip.duration <= 15)
                let bytes = clip.wav
                #expect(bytes.starts(with: "RIFF".utf8))
                #expect(bytes.dropFirst(8).starts(with: "WAVE".utf8))
                let count = AVAudioFrameCount((bytes.count - 44) / 2)
                let sample = try #require(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: count))
                input.framePosition = Int64((clip.start * 16_000).rounded())
                var expected = Data()
                while expected.count < Int(count) * 2 {
                    try input.read(into: sample, frameCount: count - UInt32(expected.count / 2))
                    try #require(sample.frameLength > 0)
                    let pointer = try #require(sample.int16ChannelData?[0])
                    expected.append(Data(bytes: pointer, count: Int(sample.frameLength) * 2))
                }
                let actual = Data(bytes.dropFirst(44))
                #expect(expected == actual)
            }
        }
    }

    @Test func aSlowProviderCannotBufferTheWholeCall() async throws {
        let queue = LiveClipQueue()
        for i in 0..<60 {
            queue.send(RecordedClip(source: .system, frame: Int64(i * 16_000), pcm: Data(repeating: 5, count: 32_000)))
        }
        queue.finish()
        var received = 0
        do {
            for try await _ in queue.stream { received += 1 }
            Issue.record("Overflow must be explicit.")
        } catch { #expect(error is ClipFailure) }
        #expect(received == 8)
    }

    @Test func overflowPreventsUploadingBufferedAudioOnBothTracks() async throws {
        let queue = LiveClipQueue(separateMicrophone: true, byteLimit: 64_000)
        let mic = RecordedClip(source: .microphone, frame: 0, pcm: Data(repeating: 5, count: 32_000))
        let system = RecordedClip(source: .system, frame: 0, pcm: Data(repeating: 5, count: 32_000))
        #expect(queue.send(mic))
        #expect(queue.send(system))
        var iterator = queue.stream.makeAsyncIterator()
        let first = try #require(try await iterator.next())
        try queue.beginDelivery(first)
        #expect(queue.send(system))
        #expect(!queue.send(system))
        #expect(throws: ClipFailure.behind) { try queue.beginDelivery(mic) }
        #expect(throws: ClipFailure.behind) { try queue.beginDelivery(system) }
    }
}
