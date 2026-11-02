import Foundation

/// An approval waiting for an answer, as a surface that joins late shows it.
public struct ApprovalCard: Codable, Sendable, Equatable, Identifiable {
    public var id: String, taskID: TaskID?, tool: String, action: String, summary: String, risk: Risk, expiresAt: Date
    public init(id: String, taskID: TaskID?, tool: String, action: String, summary: String, risk: Risk, expiresAt: Date) {
        self.id = id; self.taskID = taskID; self.tool = tool; self.action = action; self.summary = summary; self.risk = risk; self.expiresAt = expiresAt
    }
}
