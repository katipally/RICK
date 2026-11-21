import Foundation

/// The tools a person ruled out in their own words ("not the shell or file tools", "use the UI for everything"), read from one message.
/// Those tools are not offered for the turn: an approval mode decides whether a call needs a card, never whether the person already said no.
public struct ToolRestriction: Sendable, Equatable {
    public let tools: Set<String>

    public var isEmpty: Bool { tools.isEmpty }
    public func allows(_ tool: String) -> Bool { !tools.contains(tool) }

    /// What "UI only" closes: every way to do an app's work without its window. The dedicated tools (calendar, mail, web) stay offered; the prompt's rule that how the user asked is part of the goal keeps them from standing in for an app the person named.
    private static let outsideTheUI: Set<String> = ["shell", "files", "automation", "app"]
    private static let negators: Set<String> = ["not", "no", "never", "dont", "don't", "cant", "can't", "cannot", "without", "avoid", "skip", "instead", "rather"]
    /// Words that may sit between a negator and the tool it rules out: "not the shell or file tools", "don't run any terminal commands".
    private static let fillers: Set<String> = ["use", "using", "run", "running", "execute", "executing", "call", "calling", "the", "a", "an", "any", "my", "your", "rick's", "to", "in", "into", "on", "via", "through", "with", "by", "from", "of", "than", "or", "and", "nor", "either", "tool", "tools", "command", "commands"]
    private static let uiNames: Set<String> = ["ui", "gui", "interface", "interfaces"]
    private static let exclusive: Set<String> = ["only", "exclusively", "solely"]
    private static let uiFillers: Set<String> = ["the", "a", "an", "app", "apps", "app's", "its", "their", "each", "own", "use", "using", "in", "on", "through", "via", "with", "within"]
    private static let everything: Set<String> = ["everything", "all", "anything"]

    public init(_ words: TurnIntent.Words) {
        let tokens = words.tokens
        var tools: Set<String> = []
        for (start, token) in tokens.enumerated() where Self.negators.contains(token) { tools.formUnion(Self.ruledOut(after: start, in: tokens)) }
        for (index, token) in tokens.enumerated() where Self.uiNames.contains(token) && Self.exclusivelyUI(at: index, in: tokens) { tools.formUnion(Self.outsideTheUI) }
        self.tools = tools
    }

    public init(_ text: String) { self.init(TurnIntent.Words(text)) }

    /// The one line a turn with a restriction adds to its context, so the model works within it instead of looking for another route. Empty when nothing was ruled out.
    public var note: String {
        isEmpty ? "" : "The user ruled out these tools for this request, so they are not available: \(tools.sorted().joined(separator: ", ")). If the work cannot be done without them, say so; never reach the same result another way."
    }

    /// The tools named in the run of fillers and tool words that follows `start`. A bare "files" counts only inside a list that already named another tool, so "don't use my files for training" rules nothing out. O(run length).
    private static func ruledOut(after start: Int, in tokens: [String]) -> Set<String> {
        var found: Set<String> = []
        var index = start + 1
        while index < tokens.count {
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            switch (tokens[index], next) {
            case ("shell", _), ("terminal", _), ("bash", _), ("zsh", _): found.insert("shell")
            case ("cli", _), ("command-line", _): found.formUnion(["shell", "app"])
            case ("command", "line"): found.formUnion(["shell", "app"]); index += 1
            case ("applescript", _), ("osascript", _): found.insert("automation")
            case ("filesystem", _): found.insert("files")
            case ("file", "system"): found.insert("files"); index += 1
            case ("file", "tool"), ("file", "tools"), ("files", "tool"), ("files", "tools"), ("file", "operations"), ("files", "operations"), ("file", "commands"), ("files", "commands"): found.insert("files"); index += 1
            case ("file", _) where !found.isEmpty, ("files", _) where !found.isEmpty: found.insert("files")
            case (let word, _) where fillers.contains(word): break
            default: return found
            }
            index += 1
        }
        return found
    }

    /// "UI only", "only through the app's interface", "the UI for everything". O(fillers around the word).
    private static func exclusivelyUI(at index: Int, in tokens: [String]) -> Bool {
        let after = tokens.dropFirst(index + 1).prefix(2)
        if let first = after.first, exclusive.contains(first) || first == "for" && after.count == 2 && everything.contains(after.last!) { return true }
        var before = index - 1
        while before >= 0, uiFillers.contains(tokens[before]) { before -= 1 }
        return before >= 0 && exclusive.contains(tokens[before])
    }
}
