import Foundation
import RChat
import RCore
import RPhone
import UIKit

/// The phone's own tools ask here. Each request waits for `answer(_:_:holdMs:)`, for the asking task to be cancelled, or for the approver's timeout to cancel it.
@MainActor @Observable
final class PhoneApprovalQueue: ApprovalPresenter {
    private(set) var pending: [ApprovalView] = []
    @ObservationIgnored private var waiting: [String: CheckedContinuation<ApprovalDecision, Never>] = [:]

    /// The approver's own default, so a card never outlives the question it shows.
    private static let lifetime: TimeInterval = 600

    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        let id = UUID().uuidString
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .deny); return }
                waiting[id] = continuation
                let now = Date.now
                pending.append(ApprovalView(id: id, taskID: request.taskID, taskTitle: request.taskLabel, tool: request.tool, action: request.action, summary: request.summary, risk: request.risk, shownRisk: request.shownRisk,
                                            deviceName: String(localized: "This \(UIDevice.current.localizedModel)"), expiresAt: now.addingTimeInterval(Self.lifetime), createdAt: now, state: .pending, scopes: request.scopes))
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id, .deny) }
        }
    }

    /// A high-stakes allow, or one that lasts beyond this action, stays pending until it comes after the full hold. A scope the request did not offer is allowed once.
    func answer(_ id: String, _ decision: ApprovalDecision, holdMs: Int) {
        guard let approval = pending.first(where: { $0.id == id }), decision == .deny || !(approval.requiresHold || decision != .allowOnce) || holdMs >= WorkLimits.holdToAllowMs else { return }
        resolve(id, approval.scopes.contains(decision) || decision == .deny ? decision : .allowOnce)
    }

    private func resolve(_ id: String, _ decision: ApprovalDecision) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        pending.removeAll { $0.id == id }
        continuation.resume(returning: decision)
    }
}
