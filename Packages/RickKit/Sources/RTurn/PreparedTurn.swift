import Foundation
import RChat
import RToolsCore

/// One turn ready to run: the model, what it is asked, and what to release afterwards.
public struct PreparedTurn: Sendable {
    public var model: any ChatModel
    public var request: ModelRequest
    public var cleanup: @Sendable () async -> Void
    /// Told of a task's turn once it ended on its own, with the steps it took, so the app can review it for a skill.
    public var reviewed: (@Sendable (SkillTurn) async -> Void)?
    /// Told how any turn ended, with the person's own words when they typed the request, so the app can learn the route of a verified run, score the routes the turn was offered
    /// and look back at a run that went wrong.
    public var learned: (@Sendable (TurnEnding) async -> Void)?
    /// Filled by `ask_user` during a background turn. A turn that ends with a question in it parks until the person answers.
    public var question: QuestionBox?
    /// The context lines the turn's message carried, which a conversation keeps on the message.
    public var context: String
    /// The newest message exactly as the model was sent it, when that holds more than the stored one does (a glance picture and its note ride only the request). The conversation keeps it in memory so a later turn replays it.
    public var sent: NeutralMessage?
    public init(model: any ChatModel, request: ModelRequest, context: String = "", sent: NeutralMessage? = nil, cleanup: @escaping @Sendable () async -> Void = {}, reviewed: (@Sendable (SkillTurn) async -> Void)? = nil, question: QuestionBox? = nil, learned: (@Sendable (TurnEnding) async -> Void)? = nil) {
        self.model = model; self.request = request; self.context = context; self.sent = sent; self.cleanup = cleanup; self.reviewed = reviewed; self.question = question; self.learned = learned
    }
}
