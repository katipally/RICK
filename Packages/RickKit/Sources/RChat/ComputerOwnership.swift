import Foundation

/// Admission covers the entire async call, including approvals and model review.
/// Parent and worker admission is symmetric; a worker cannot overtake a parent
/// operation that was already in flight when delegation was proposed.
@MainActor final class ComputerOwnership {
    enum Owner { case parent, worker }
    private var holder: (id: UUID, owner: Owner)?
    private var stopped = false

    func acquire(_ owner: Owner) throws -> UUID {
        try Task.checkCancellation()
        guard !stopped else { throw SoftFailure("Computer turn ended.") }
        guard holder == nil else { throw SoftFailure("Another computer operation owns this turn. Wait for it to finish before starting input or delegation.") }
        let id = UUID()
        holder = (id, owner)
        return id
    }
    func release(_ id: UUID) {
        if holder?.id == id { holder = nil }
    }
    func finish() { stopped = true; holder = nil }
}
