import Foundation
import FoundationModels

@Generable public enum PlanStatus: String, Sendable { case pending, in_progress, completed }

@Generable public struct PlanStep: Sendable {
    @Guide(description: "What this step does") public var step: String
    public var status: PlanStatus
}

@Generable public struct UpdatePlanArguments: Sendable {
    @Guide(description: "Every step in order; replaces the old plan") public var plan: [PlanStep]
}

extension UpdatePlanArguments {
    public static let toolName = "update_plan"
    public static let maxSteps = 12, maxStepCharacters = 160
}
