import Foundation

/// What one user message is for, decided once per turn from the words the person typed. Everything that exists only for
/// desktop work (guidance, the screen hint, screen reads, computer tools) and every tool-free reply keys off this answer.
public enum TurnIntent: Sendable, Equatable {
    case smallTalk, task, desktop

    /// The tools that read or act on the Mac's apps and screen.
    public static let desktopTools: Set<String> = ["computer", "type_text", "computer_use", "screen_context", "delegate"]

    /// Greetings, thanks and checks that Rick is there. A message is small talk only when every word is one of these, so any other word makes it a task.
    private static let chatter: Set<String> = [
        "hi", "hey", "hello", "hiya", "howdy", "yo", "sup", "thanks", "thank", "thx", "ty", "cheers", "cool", "nice", "great", "awesome", "perfect", "welcome",
        "good", "morning", "afternoon", "evening", "night", "bye", "goodbye", "later", "you", "so", "much", "very", "a", "lot", "how", "are", "doing", "going",
        "today", "hows", "how's", "what's", "whats", "up", "there", "can", "hear", "me", "it", "rick", "test", "testing", "lol", "haha"
    ]
    private static let smallTalkLimit = 8

    /// Apps by name. A message that only starts or quits one is a job for the `apps` tool, not for the desktop tools.
    private static let appWords: Set<String> = ["app", "finder", "browser", "safari", "chrome", "firefox", "xcode", "terminal", "slack", "textedit"]
    private static let desktopWords: Set<String> = appWords.union([
        "screen", "screenshot", "click", "window", "desktop", "type", "press", "scroll", "menu", "button",
        "tab", "open", "close", "focus", "select", "field", "form", "keyboard", "mouse", "cursor", "delegate", "sub-agent", "subagent"
    ])
    private static let launchVerbs: Set<String> = ["open", "launch", "quit", "start"]
    private static let desktopPhrases = ["on screen", "looking at", "look at this", "can you see", "do you see", "see this"]
    /// "this week" points at a date, not at something on the screen.
    private static let timeWords: Set<String> = ["week", "weekend", "month", "year", "morning", "afternoon", "evening", "time", "quarter", "weeks", "months", "years"]

    public var toolsAllowed: Bool { self != .smallTalk }

    /// `desktop` is for a caller that already knows the turn is desktop work, such as a picked skill. `history` is the conversation so far.
    /// Desktop words win, then small talk, then a conversation whose last two turns used a desktop tool; everything else is a task.
    public static func classify(_ words: String, history: [NeutralMessage] = [], desktop: Bool = false) -> TurnIntent {
        if desktop { return .desktop }
        let tokens = Self.tokens(words)
        if launchesAnApp(tokens) { return .task }
        if mentionsDesktop(tokens) { return .desktop }
        if !tokens.isEmpty, tokens.count <= smallTalkLimit, tokens.allSatisfy(chatter.contains) { return .smallTalk }
        return continuesDesktopWork(history) ? .desktop : .task
    }

    /// Turn context for a message that only starts or quits an app. The apps tool is usually behind find_tools, and the computer tools would also work but are the fallback.
    public static let appNote = "To open or quit an app, use the apps tool; if it is not listed, run find_tools with the words open app, not the app's name, then use_tool. Use computer only for controls inside an app."

    /// Whether the message only starts or quits an app, such as "open Safari". O(words).
    public static func launchesAnApp(_ words: String) -> Bool { launchesAnApp(tokens(words)) }

    /// Broad on purpose: a miss only defers the computer tools behind find_tools, a false hit adds the desktop notes to one turn. O(words + phrases x length).
    public static func mentionsDesktop(_ words: String) -> Bool {
        let tokens = tokens(words)
        return !launchesAnApp(tokens) && mentionsDesktop(tokens)
    }

    /// The part of a user message the person wrote: no attached file text and no card data.
    public static func typedWords(of message: NeutralMessage) -> String {
        message.content.compactMap { if case .text(let text) = $0, !text.hasPrefix("Attached file: ") { WidgetCard.typedWords(text) } else { nil } }.joined(separator: "\n")
    }

    private static func tokens(_ words: String) -> [String] {
        words.lowercased().split { !$0.isLetter && !$0.isNumber && !"'’-".contains($0) }
            .map { $0.replacingOccurrences(of: "’", with: "'") }.filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    /// "open Safari", "quit Slack": a launch verb followed by nothing that is about the screen itself. Clicking or typing in the app is still desktop work.
    private static func launchesAnApp(_ tokens: [String]) -> Bool {
        guard let verb = tokens.first, launchVerbs.contains(verb) else { return false }
        return !mentionsDesktop(Array(tokens.dropFirst()), ignoring: appWords)
    }

    private static func mentionsDesktop(_ tokens: [String], ignoring ignored: Set<String> = []) -> Bool {
        for (index, token) in tokens.enumerated() {
            let singular = token.hasSuffix("s") ? String(token.dropLast()) : token
            if (desktopWords.contains(token) && !ignored.contains(token)) || (desktopWords.contains(singular) && !ignored.contains(singular)) { return true }
            if ["this", "these", "here"].contains(token), !timeWords.contains(index + 1 < tokens.count ? tokens[index + 1] : "") { return true }
        }
        let text = " " + tokens.joined(separator: " ") + " "
        return desktopPhrases.contains { text.contains(" \($0) ") }
    }

    /// A desktop tool finished in either of the two turns before this one, so a short follow-up such as "the second one" is still desktop work. O(messages).
    private static func continuesDesktopWork(_ history: [NeutralMessage]) -> Bool {
        let users = history.indices.filter { history[$0].role == .user }
        return history[(users.count > 2 ? users[users.count - 3] : 0)...].contains {
            $0.content.contains { if case .tool(let step) = $0 { step.status == .done && desktopTools.contains(step.name) } else { false } }
        }
    }
}
