import Foundation

public enum AgentEvent: Sendable {
    case runStarted
    case textSnapshot(String)
    case contextTrimmed
    case assistantMessage(NeutralMessage)
    case completed(StopReason)
    case failed(String)
    case aborted
}
