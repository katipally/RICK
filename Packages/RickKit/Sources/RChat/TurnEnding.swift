import Foundation

/// How a turn ended, for what the app learns from it.
public struct TurnEnding: Sendable {
    public var end: ReplyEnd
    public var source: TurnSource
    public var channel: TurnChannel
    /// The person's own typed or spoken words (`isPersonsOwnRequest`, no mention), else nil.
    public var goal: String?
    /// `job.userWords` when not empty, else a stored prompt such as a watch's instructions (`storedPrompt`), else nil: never a brief a model wrote.
    public var request: String?
    public var steps: [ToolStep]
    public var reply: String
    public var conversation: String?
    public var taskID: TaskID?

    public init(end: ReplyEnd, source: TurnSource, channel: TurnChannel, goal: String?, request: String?, steps: [ToolStep], reply: String, conversation: String?, taskID: TaskID?) {
        self.end = end; self.source = source; self.channel = channel; self.goal = goal; self.request = request
        self.steps = steps; self.reply = reply; self.conversation = conversation; self.taskID = taskID
    }
}
