import Foundation
import RHome

/// How much of the active model's context one tool result may take, so a few large results cannot use up the
/// window after a task has already started.
public struct ResultBudget: Sendable {
    /// For callers that do not know the active model: Apple's 8K window.
    public static let fallback = ResultBudget(contextTokens: RickLimits.Context.defaultWindow)

    public let characters: Int
    public let contextTokens: Int
    /// Where a result over the budget is saved whole. Without one `spilling` only cuts.
    public let spill: ResultSpill?

    /// About 1/8 of `contextTokens` in characters, and never below a usable page.
    public init(contextTokens: Int, spill: ResultSpill? = nil) {
        self.contextTokens = contextTokens
        self.spill = spill
        characters = max(RickLimits.Context.results(window: contextTokens), 1_000)
    }

    /// `text` cut to the budget (or `ceiling`, when that is smaller), with a note when something was dropped. A `floor` lifts the budget for a result the task cannot do without.
    public func cap(_ text: String, ceiling: Int = .max, floor: Int = 0) -> String {
        let limit = min(max(characters, floor), ceiling)
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n[Result cut to fit the model’s context: \(text.count - limit) characters left. Ask for a narrower part.]"
    }

    /// `text` when it fits the budget, else its first part and the line saying where the whole is saved, together within the budget so a replay does not cut it again. `cap` when nothing can be saved.
    public func spilling(_ text: String) -> String {
        guard text.count > characters, let line = spill?.save(text) else { return cap(text) }
        return String(text.prefix(max(characters - line.count - 1, 0))) + "\n" + line
    }
}
