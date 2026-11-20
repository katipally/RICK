import CryptoKit
import Foundation

/// One computer action at a time, first come first served, because the accessibility, capture and input calls under it cannot be cancelled and two at once would act on
/// a screen the other is changing. An identical request that arrives while one is queued or running joins it and shares its result, so a repeated call does not act twice. A request
/// that waited longer than `maxWait` is dropped: the screen it was written against has moved on. Nothing waits without a bound.
actor SingleFlight {
    /// The longest a queued request waits (cua-driver's single-flight gate drops it the same way).
    static let maxWait = Duration.seconds(5)

    /// The request waited too long; the model must read the window again.
    struct Stale: Error, Equatable {}

    private struct Waiter { let id: Int; let resume: CheckedContinuation<Void, any Error> }
    private var busy = false
    private var waiters: [Waiter] = []
    private var nextID = 0
    private var flights: [String: Task<ComputerResult, any Error>] = [:]

    /// SHA-256 of what a request says, as hex. Equal requests have equal fingerprints.
    static func fingerprint(_ description: String) -> String {
        SHA256.hash(data: Data(description.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Runs `work` when its turn comes, or returns the result of the identical request already queued or running. O(1) per request besides the hash.
    func run(fingerprint: String, wait: Duration = SingleFlight.maxWait, _ work: @escaping @Sendable () async throws -> ComputerResult) async throws -> ComputerResult {
        let flight = flights[fingerprint] ?? Task { try await self.turn(wait: wait, work) }
        flights[fingerprint] = flight
        defer { if flights[fingerprint] == flight { flights[fingerprint] = nil } }
        return try await withTaskCancellationHandler { try await flight.value } onCancel: { flight.cancel() }
    }

    private func turn(wait: Duration, _ work: @Sendable () async throws -> ComputerResult) async throws -> ComputerResult {
        try await ComputerPhase.measure("computer.gate") { try await enter(wait: wait) }
        defer { leave() }
        return try await work()
    }

    private func enter(wait: Duration) async throws {
        guard busy else { busy = true; return }
        let id = nextID
        nextID += 1
        let timer = Task { [self] in
            guard (try? await Task.sleep(for: wait)) != nil else { return }
            drop(id, Stale())
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters.append(Waiter(id: id, resume: $0)) }
        } onCancel: {
            Task { await self.drop(id, CancellationError()) }
        }
    }

    private func drop(_ id: Int, _ error: any Error) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).resume.resume(throwing: error)
    }

    private func leave() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume.resume() }
    }
}
