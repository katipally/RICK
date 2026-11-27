import Foundation

public struct SkillTurn: Sendable {
    public var request: String
    public var steps: [ToolStep]
    public var reply: String
    public var end: ReplyEnd
    public init(request: String, steps: [ToolStep], reply: String, end: ReplyEnd = .complete) { self.request = request; self.steps = steps; self.reply = reply; self.end = end }
}
