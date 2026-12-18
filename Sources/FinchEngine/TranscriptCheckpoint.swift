import AVFoundation
import CryptoKit
import Foundation
import Synchronization

/// Small, content-free description exposed to the meeting UI. Never use it
/// as authorization to send audio or references.
public struct PendingTranscription: Identifiable, Sendable, Equatable {
    @TaskLocal public static var assembled: (@Sendable (UUID) -> Void)?
    @TaskLocal public static var began: (@Sendable (UUID) -> Void)?
    public let id: UUID
    public let provider: ModelProvider
    public let completed: Int
    public let total: Int
    public let canShorten: Bool
    public let references: [UUID]
    public let enhanced: Bool
    public let labels: Bool
    public let paired: Bool
    public let clipSize: Double
    public let kbps: Int?
    public let pieceIndex: Int?

    @concurrent public static func load(_ id: UUID, vault: NotebookVault) async throws -> Self? {
        try vault.processing(TranscriptCheckpoint.State.self, file: .transcription, for: id)?.summary
    }

    public static func discard(_ id: UUID, vault: NotebookVault) throws {
        try vault.clearProcessing(.transcription, for: id)
    }
}

public enum TranscriptRecoveryError: Error, LocalizedError, Equatable {
    case changed, storage
    public var errorDescription: String? {
        switch self {
        case .changed: String(localized: "The recording, model or voice references changed. No clips were sent. Restore the previous settings or start a new transcription.")
        case .storage: String(localized: "Could not read or save transcription progress. Check available disk space. The original transcript is unchanged.")
        }
    }
}

/// Stable indices are also speaker namespaces. Splitting appends a right
/// child without shifting any completed sibling's namespace or clock.
final class TranscriptCheckpoint: Sendable {
    struct Slot: Codable, Sendable {
        var range: Range<Double>
        var result: TranscriptClip?
        var shorten = false
    }

    struct Track: Codable, Sendable {
        let source: Data
        let plan: String
        let initialCount: Int
        var slots: [Slot]

        var finished: [TranscriptClip] { slots.compactMap(\.result).sorted { $0.start < $1.start } }
    }

    struct Recipe: Codable, Equatable, Sendable {
        let provider: ModelProvider
        let origin: MeetingOrigin
        let enhanced: Bool
        let labels: Bool
        let paired: Bool
        let clipSize: Double
        let kbps: Int?
        let pieceIndex: Int?
        let references: [UUID]
        let sounds: [Data]
        let version: Int
    }

    struct State: Codable, Sendable {
        let id: UUID
        let recipe: Recipe
        var tracks: [AudioTrack: Track]

        var summary: PendingTranscription {
            PendingTranscription(id: id, provider: recipe.provider,
                completed: tracks.values.reduce(0) { $0 + $1.slots.count { $0.result != nil } },
                total: tracks.values.reduce(0) { $0 + $1.slots.count },
                canShorten: tracks.values.contains { $0.slots.contains { $0.result == nil && $0.shorten } },
                references: recipe.references,
                enhanced: recipe.enhanced, labels: recipe.labels, paired: recipe.paired,
                clipSize: recipe.clipSize, kbps: recipe.kbps, pieceIndex: recipe.pieceIndex)
        }
    }

    private let vault: NotebookVault
    private let owner: UUID
    private let state: Mutex<State>

    init(vault: NotebookVault, owner: UUID, recipe: Recipe, tracks: [AudioTrack: Track], resuming: UUID?,
         shortenFailed: Bool) throws {
        self.vault = vault
        self.owner = owner
        let prior: State?
        do { prior = try vault.processing(State.self, file: .transcription, for: owner) }
        catch { throw TranscriptRecoveryError.storage }
        if let prior, prior.recipe == recipe, prior.tracks.count == tracks.count,
           tracks.allSatisfy({ key, value in
               prior.tracks[key]?.source == value.source && prior.tracks[key]?.plan == value.plan
           }), resuming == nil || prior.id == resuming {
            // The adaptive ceiling may have been learned since the first run.
            // Always resume the original boundaries, including any splits.
            state = Mutex(prior)
            if shortenFailed, resuming != nil {
                for (key, layout) in prior.tracks {
                    for (index, slot) in layout.slots.enumerated() where slot.result == nil && slot.shorten {
                        let mid = TranscriptionPlan.frame((slot.range.lowerBound + slot.range.upperBound) / 2)
                        _ = try split(track: key, index: index, at: mid)
                    }
                }
            }
        } else {
            guard resuming == nil else { throw TranscriptRecoveryError.changed }
            let fresh = State(id: UUID(), recipe: recipe, tracks: tracks)
            do { try vault.saveProcessing(fresh, file: .transcription, for: owner) }
            catch { throw TranscriptRecoveryError.storage }
            state = Mutex(fresh)
        }
    }

    func track(_ key: AudioTrack) -> Track { state.withLock { $0.tracks[key]! } }

    private func mutate<T: Sendable>(_ body: (inout State) -> T) throws -> T {
        try state.withLock { state in
            let result = body(&state)
            do { try vault.saveProcessing(state, file: .transcription, for: owner) }
            catch { throw TranscriptRecoveryError.storage }
            return result
        }
    }

    func accept(_ clip: TranscriptClip) throws {
        guard clip.isFinal else { throw ModelError.incomplete }
        try mutate { $0.tracks[clip.track]!.slots[clip.index].result = clip }
    }

    func allowShorterRetry(track: AudioTrack, index: Int) throws {
        try mutate { $0.tracks[track]!.slots[index].shorten = true }
    }

    func split(track: AudioTrack, index: Int, at mid: Double) throws -> Int {
        try mutate { state in
            let range = state.tracks[track]!.slots[index].range
            let id = state.tracks[track]!.slots.count
            state.tracks[track]!.slots[index] = Slot(range: range.lowerBound..<mid)
            state.tracks[track]!.slots.append(Slot(range: mid..<range.upperBound))
            return id
        }
    }

    /// Fingerprint the actual 16 kHz audio, including the exact rendered
    /// timeline for edits. Exclude mutable file headers and paths.
    @concurrent static func fingerprint(_ url: URL) async throws -> Data {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.sampleRate == AudioFiles.rate, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536),
              let samples = buffer.int16ChannelData?[0] else { throw AudioFiles.Failure.format }
        var hash = SHA256()
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { throw AudioFiles.Failure.conversion }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: samples, count: Int(buffer.frameLength) * 2))
        }
        return Data(hash.finalize())
    }
}
