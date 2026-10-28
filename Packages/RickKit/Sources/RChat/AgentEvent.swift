import Foundation

public enum AgentEvent: Sendable {
    case runStarted
    case textSnapshot(String)
    case thinkingSnapshot(String)
    case toolStep(ToolStepEvent)
    case contextTrimmed
    case assistantMessage(NeutralMessage)
    case completed(StopReason)
    case failed(String)
}
