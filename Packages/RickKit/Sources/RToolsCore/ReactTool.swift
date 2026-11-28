import Foundation
import FoundationModels
import RChat
import RHome

@Generable public struct ReactArguments: Sendable {
    @Guide(description: "One emoji, a single character") public var emoji: String
}

/// Puts Rick's reaction on the message the turn answers. A reaction is a small signal on the person's message, never a reply, so it takes no approval and sends nothing anywhere.
public struct ReactTool: Tool {
    public static let toolName = "react"
    public let name = ReactTool.toolName
    public let description = "Put one emoji reaction on the user's current message, only when it feels natural: thanks, a joke, good news, excitement. Rarely; most turns need none. It is not a reply and never takes the place of answering."
    let gate: ToolGate
    let place: @Sendable (String) async throws -> Void

    /// `place` stores the emoji on the message of this turn.
    public init(approver: Approver, trace: ToolTrace, taskID: TaskID?, caller: String, place: @escaping @Sendable (String) async throws -> Void) {
        gate = ToolGate(approver: approver, trace: trace, taskID: taskID, caller: caller)
        self.place = place
    }

    public func call(arguments a: ReactArguments) async throws -> String {
        try await gate.run(name, "react", Page.clip(a.emoji, 16), ask: { nil }) {
            guard let emoji = Reaction.emoji(a.emoji) else { throw ChatError.invalidRequest("Send exactly one emoji.") }
            try await place(emoji)
            return "Reacted with \(emoji). Still answer the message in words."
        }
    }
}
