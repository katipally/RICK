import Foundation
import Observation

extension ApprovalRequest {
    /// The first line says what will happen; `detail` is the exact text to review.
    public var headline: String { String(summary.prefix { !$0.isNewline }) }
    public var detail: String { String(summary.drop { !$0.isNewline }).trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Holds approval requests for the notch to show one at a time, oldest first.
/// Every request is answered exactly once: by `decide`, by cancelling the asking task,
/// or by `cancelAll`.
@MainActor @Observable
public final class InlineApprovalPresenter: ApprovalPresenter {
    public struct Pending: Identifiable, Equatable {
        public let id: UUID
        public let request: ApprovalRequest
    }

    public private(set) var queue: [Pending] = []
    /// False while a high-stakes request is new or any request has just replaced an answered one, so a stray double-click cannot allow it.
    public private(set) var isArmed = true
    public var current: Pending? { queue.first }

    private let armingDelay: Duration
    private let advanceDelay: Duration
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<ApprovalDecision, Never>] = [:]
    @ObservationIgnored private var arming: Task<Void, Never>?
    @ObservationIgnored private var answeredAt: ContinuousClock.Instant?

    public init(armingDelay: Duration = Risk.armingDelay, advanceDelay: Duration = .milliseconds(350)) {
        self.armingDelay = armingDelay
        self.advanceDelay = advanceDelay
    }

    public func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .deny); return }
                waiting[id] = continuation
                queue.append(Pending(id: id, request: request))
                if queue.count == 1 { arm() }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id, .deny) }
        }
    }

    /// Answers the request on screen. Allowing is ignored until armed; denying never waits.
    /// A card passes its own `id` so a click on one that is fading out cannot answer the next request.
    public func decide(_ decision: ApprovalDecision, for id: UUID? = nil) {
        guard let head = queue.first, id == nil || id == head.id else { return }
        if decision == .deny { resolve(head.id, .deny); return }
        guard isArmed else { return }
        resolve(head.id, decision)
    }

    /// Restarts the arming delay when a high-risk card actually reaches the screen, so a click that opened the notch cannot land on it.
    public func cardAppeared(_ id: UUID) {
        if queue.first?.id == id, queue[0].request.risk.isHighStakes { arm() }
    }

    /// Denies everything waiting except what `keep` holds: Stop and a finished turn leave a background task's requests for its owner, and app quit keeps none.
    public func cancelAll(keeping keep: (ApprovalRequest) -> Bool = { _ in false }) {
        let head = queue.first?.id
        let doomed = queue.filter { !keep($0.request) }.map(\.id)
        queue.removeAll { doomed.contains($0.id) }
        let drained = doomed.compactMap { waiting.removeValue(forKey: $0) }
        answeredAt = nil
        if queue.first?.id != head { arm() }
        for continuation in drained { continuation.resume(returning: .deny) }
    }

    private func resolve(_ id: UUID, _ decision: ApprovalDecision) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        let wasCurrent = queue.first?.id == id
        queue.removeAll { $0.id == id }
        if wasCurrent { answeredAt = .now; arm() }
        continuation.resume(returning: decision)
    }

    /// A high-risk head waits `armingDelay`. Any head that arrives or advances within `advanceDelay` of an answer waits out the rest of it,
    /// so the second click of a double-click on the previous card cannot answer this one.
    private func arm() {
        arming?.cancel()
        guard let head = queue.first else { isArmed = true; return }
        let sinceAnswer = answeredAt.map { ContinuousClock.now - $0 } ?? advanceDelay
        let delay = head.request.risk.isHighStakes ? armingDelay : advanceDelay - sinceAnswer
        guard delay > .zero else { isArmed = true; return }
        isArmed = false
        arming = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, queue.first?.id == head.id else { return }
            isArmed = true
        }
    }
}
