import Foundation

/// Process-wide turn-taking for desktop apps. Different apps run together; calls to one app run one at a time,
/// first come first served. An exclusive lease waits for everything and blocks everything behind it, for work that takes
/// the whole desktop (an app brought forward).
@MainActor final class AppLocks {
    static let shared = AppLocks()

    /// Ends once, however often it is called.
    @MainActor final class Lease {
        private var release: (() -> Void)?
        fileprivate init(_ release: @escaping () -> Void) { self.release = release }
        func end() { release?(); release = nil }
    }

    private enum Kind: Equatable { case pid(pid_t), exclusive }
    private struct Waiter {
        let id: UUID
        let kind: Kind
        let grant: CheckedContinuation<Lease, any Error>
    }

    private var waiters: [Waiter] = []
    private var held: Set<pid_t> = []
    private var exclusiveHeld = false

    var waiting: Int { waiters.count }
    var holding: Int { held.count + (exclusiveHeld ? 1 : 0) }

    func acquire(pid: pid_t) async throws -> Lease { try await ComputerPhase.measure("computer.lock") { try await wait(.pid(pid)) } }
    func acquireExclusive() async throws -> Lease { try await ComputerPhase.measure("computer.lock", "exclusive") { try await wait(.exclusive) } }

    private func wait(_ kind: Kind) async throws -> Lease {
        try Task.checkCancellation()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // The handler can run before this body does; the waiter would then never be cancelled.
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                waiters.append(Waiter(id: id, kind: kind, grant: continuation))
                drain()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).grant.resume(throwing: CancellationError())
        drain()
    }

    /// Grants in arrival order. The first exclusive waiter is a barrier: nothing queued behind it is granted before it. O(waiters).
    private func drain() {
        var index = 0
        while index < waiters.count, !exclusiveHeld {
            let waiter = waiters[index]
            switch waiter.kind {
            case .exclusive:
                guard held.isEmpty else { return }
                exclusiveHeld = true
                waiters.remove(at: index)
                waiter.grant.resume(returning: Lease { [weak self] in self?.exclusiveHeld = false; self?.drain() })
                return
            case .pid(let pid):
                guard !held.contains(pid) else { index += 1; continue }
                held.insert(pid)
                waiters.remove(at: index)
                waiter.grant.resume(returning: Lease { [weak self] in self?.held.remove(pid); self?.drain() })
            }
        }
    }
}
