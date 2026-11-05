import Foundation
import FoundationModels
import RChat

/// Keeps the model's own checklist for a long job. It changes nothing outside the chat, so it never asks. The turn loop reads the same call
/// to know which steps are open, and tells the model once if it ends its reply with some still open.
public struct UpdatePlanTool: Tool {
    public let name = UpdatePlanArguments.toolName
    public let description = "Step list for a job of 3+ steps. Send every step each time, one in_progress at most."
    let gate: ToolGate

    public func call(arguments a: UpdatePlanArguments) async throws -> String {
        try await gate.run(name, "update", "\(a.plan.count) steps", ask: { nil }) {
            guard (1...UpdatePlanArguments.maxSteps).contains(a.plan.count) else { throw ChatError.invalidRequest("Give 1 to \(UpdatePlanArguments.maxSteps) steps.") }
            return "Plan updated:\n" + a.plan.map { Self.mark($0.status) + " " + Page.clip($0.step, UpdatePlanArguments.maxStepCharacters) }.joined(separator: "\n")
        }
    }

    private static func mark(_ status: PlanStatus) -> String {
        switch status {
        case .pending: "[ ]"
        case .in_progress: "[>]"
        case .completed: "[x]"
        }
    }
}

extension RickTools {
    /// `update_plan`, built for one turn. Kept out of `make` so `ToolDeferral` can pin it.
    public static func plan(approver: Approver, trace: ToolTrace, taskID: TaskID? = nil, caller: String = "chat") -> any Tool {
        UpdatePlanTool(gate: ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller))
    }
}
