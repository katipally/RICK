import Foundation
import RHome

/// How much of the active model's context one tool result may take, so a few large results cannot use up the
/// window after a task has already started.
public struct ResultBudget: Sendable {
    /// For callers that do not know the active model: Apple's 8K window.
    public static let fallback = ResultBudget(contextTokens: RickLimits.Context.defaultWindow)

    public let characters: Int
    public let contextTokens: Int

    /// About 1/8 of `contextTokens` in characters, and never below a usable page.
    public init(contextTokens: Int) {
        self.contextTokens = contextTokens
        characters = max(RickLimits.Context.results(window: contextTokens), 1_000)
    }

    /// `text` cut to the budget (or `ceiling`, when that is smaller), with a note when something was dropped.
    public func cap(_ text: String, ceiling: Int = .max) -> String {
        let limit = min(characters, ceiling)
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n[Result cut to fit the model’s context: \(text.count - limit) characters left. Ask for a narrower part.]"
    }
}
