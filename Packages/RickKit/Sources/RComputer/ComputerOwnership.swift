import Foundation
import RChat

/// Admission covers the entire async call, including approvals and model review.
/// Parent and worker admission is symmetric; a worker cannot overtake a parent
/// operation that was already in flight when delegation was proposed.
@MainActor final class ComputerOwnership {
    enum Owner { case parent, worker }
    private var holder: (id: UUID, owner: Owner)?
    private var shared: Set<UUID> = []
    private var stopped = false

    func acquire(_ owner: Owner) throws -> UUID {
        try Task.checkCancellation()
        guard !stopped else { throw SoftFailure("Computer turn ended.") }
        guard holder == nil, shared.isEmpty else { throw SoftFailure("Another computer operation owns this turn. Wait for it to finish before starting input or delegation.") }
        let id = UUID()
        holder = (id, owner)
        return id
    }
    func release(_ id: UUID) {
        if holder?.id == id { holder = nil }
    }

    /// Many calls to the one tool may run together, each for its own app. A worker or legacy holder excludes them, and they exclude it.
    func enterShared() throws -> UUID {
        try Task.checkCancellation()
        guard !stopped else { throw SoftFailure("Computer turn ended.") }
        guard holder == nil else { throw SoftFailure("The delegated worker owns this turn's computer tools. Wait for its report before using them directly.") }
        let id = UUID()
        shared.insert(id)
        return id
    }
    func leaveShared(_ id: UUID) { shared.remove(id) }
    func finish() { stopped = true; holder = nil; shared = [] }
}
