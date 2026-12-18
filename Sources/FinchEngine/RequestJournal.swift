import Foundation
import Synchronization

/// One instance per meeting job. Worker callbacks only publish phase changes,
/// never token deltas. Completed receipts survive cancellation and relaunch.
public final class RequestJournal: Sendable {
    private struct State {
        var active: [UUID: ModelRequest] = [:]
        var history: [ModelRequest]?
        var assembled = false
        var transcribing = false
        var writeFailed = false
    }

    private let state = Mutex(State())
    private let vault: NotebookVault
    private let id: UUID

    public init(vault: NotebookVault, id: UUID) {
        self.vault = vault
        self.id = id
    }

    public var active: [ModelRequest] { state.withLock { Array($0.active.values) } }
    public var writeFailed: Bool { state.withLock { $0.writeFailed } }
    public var transcribing: Bool { state.withLock { $0.transcribing && !$0.assembled } }

    public func began(_ owner: UUID) {
        if id == owner { state.withLock { $0.transcribing = true } }
    }

    public func assembled(_ owner: UUID) {
        if id == owner { state.withLock { $0.assembled = true } }
    }

    public func committed() {
        let clear = state.withLock { value in
            defer { value.assembled = false }
            value.transcribing = false
            return value.assembled
        }
        if clear {
            do { try PendingTranscription.discard(id, vault: vault) }
            catch { state.withLock { $0.writeFailed = true } }
        }
    }

    public func record(_ receipt: ModelRequest) {
        state.withLock { value in
            if receipt.running {
                value.active[receipt.id] = receipt
                return
            }
            value.active[receipt.id] = nil
            do {
                if value.history == nil {
                    value.history = try vault.processing([ModelRequest].self, file: .requests, for: id) ?? []
                }
                if let index = value.history?.lastIndex(where: { $0.id == receipt.id }) {
                    value.history?[index] = receipt
                } else {
                    value.history?.append(receipt)
                }
                if let count = value.history?.count, count > 200 { value.history?.removeFirst(count - 200) }
                try vault.saveProcessing(value.history ?? [], file: .requests, for: id)
            } catch { value.writeFailed = true }
        }
    }

    @concurrent public static func load(_ id: UUID, vault: NotebookVault) async throws -> [ModelRequest] {
        try vault.processing([ModelRequest].self, file: .requests, for: id) ?? []
    }
}
