import Foundation

/// A request owns one slot across catalog discovery and generation. Time spent
/// queued does not reduce its network timeout. Nothing blocks a worker thread.
actor CodexSessionPool {
    static let shared = CodexSessionPool()
    private var free = ModelClient.codexSessionLimit
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    var waitingCount: Int { waiters.count }

    func withSlot<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if free > 0 {
            free -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters.append((id, continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        defer {
            if waiters.isEmpty { free += 1 }
            else { waiters.removeFirst().continuation.resume() }
        }
        try Task.checkCancellation()
        return try await work()
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
