import Foundation

/// What one user message is for, decided once per turn from the words the person typed. It only chooses what the turn adds
/// (the board rule, the screen hint, which tools are pinned); it never removes a tool from the turn, and the screen tools work on any intent.
public enum TurnIntent: Sendable, Equatable {
    case smallTalk, task, desktop

    /// The tools that read or act on the Mac's apps and screen.
    public static let desktopTools: Set<String> = ["computer", "screen_context", "desktop_worker", "board", "walkthrough"]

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
        "screen", "screenshot", "click", "window", "desktop", "press", "scroll", "menu", "button",
        "close", "focus", "select", "keyboard", "mouse", "cursor", "delegate", "sub-agent", "subagent"
    ])
    /// What "this" must point at to mean something on screen: "remember this: my cat is Pixel" is not about the screen, "rewrite this paragraph" is.
    private static let screenNouns: Set<String> = [
        "page", "window", "screen", "app", "tab", "file", "document", "doc", "email", "message", "image", "picture", "photo", "paragraph", "text", "sentence", "selection",
        "draft", "error", "site", "website", "link", "field", "form", "menu", "button", "dialog", "popup", "folder", "code", "table", "section"
    ]
    /// "type" is a verb only when it opens the request or follows a joining word; "what type of dog" and "blood type" are nouns.
    private static let typeLeads: Set<String> = ["and", "then", "please", "can", "you", "just", "now", "to"]
    /// Running apps that have a tool of their own, so naming one is a question for that tool and not a sign the person is looking at the screen.
    private static let toolApps: Set<String> = ["calendar", "reminders", "contacts", "mail", "messages"]
    private static let launchVerbs: Set<String> = ["open", "launch", "quit", "start"]
    private static let desktopPhrases = ["on screen", "looking at", "look at this", "can you see", "do you see", "see this", "fill out", "fill in", "text field", "the field", "the form", "the tab", "this tab", "new tab"]
    /// "this week" points at a date, not at something on the screen.
    private static let timeWords: Set<String> = ["week", "weekend", "month", "year", "morning", "afternoon", "evening", "time", "quarter", "weeks", "months", "years"]

    /// The apps running now, ready to look for in a message. Build once per turn and reuse for every message of it.
    public struct AppNames: Sendable, ExpressibleByArrayLiteral {
        /// What in a message names the app. A one-word name is often an ordinary word ("notes", "hey", "mail"), so it counts only inside a phrase about using the app.
        fileprivate let phrases: [[String]]

        /// O(total length of the names).
        public init(_ names: [String]) {
            phrases = names.compactMap { name in
                let words = tokens(name)
                let joined = words.joined(separator: " ")
                guard !joined.isEmpty, !toolApps.contains(joined) else { return nil }
                return words.count > 1 ? [joined] : ["in \(joined)", "\(joined) app", "the \(joined) window", "open \(joined)", "use \(joined)", "switch to \(joined)"]
            }
        }
        public init(arrayLiteral names: String...) { self.init(names) }

        /// O(apps x phrases x length of the message).
        fileprivate func named(in tokens: [String]) -> Bool {
            let text = " " + tokens.joined(separator: " ") + " "
            return phrases.contains { $0.contains { text.contains(" \($0) ") } }
        }
    }

    /// `desktop` is for a caller that already knows the turn is desktop work, such as a picked skill. `history` is the conversation so far.
    /// `apps` are the apps running now: using one ("make the title bold in Notion") is desktop work.
    /// Desktop words win, then small talk, then a running app, then a conversation whose last two turns used a desktop tool; everything else is a task.
    public static func classify(_ words: String, history: [NeutralMessage] = [], desktop: Bool = false, apps: AppNames = []) -> TurnIntent {
        if desktop { return .desktop }
        let tokens = Self.tokens(words)
        if launchesAnApp(tokens) { return .task }
        if mentionsDesktop(tokens) { return .desktop }
        if !tokens.isEmpty, tokens.count <= smallTalkLimit, tokens.allSatisfy(chatter.contains) { return .smallTalk }
        if apps.named(in: tokens) { return .desktop }
        return continuesDesktopWork(history) ? .desktop : .task
    }

    /// Turn context for a message that only starts or quits an app. The apps tool is usually behind find_tools, and the computer tools would also work but are the fallback.
    public static let appNote = "Call apps to open or quit an app; if apps is not listed, run find_tools with \"open app\", then use_tool. Use computer launch when you will then act inside the app."

    /// Whether the message only starts or quits an app, such as "open Safari". O(words).
    public static func launchesAnApp(_ words: String) -> Bool { launchesAnApp(tokens(words)) }

    /// Broad on purpose: a miss only leaves out the desktop notes, a false hit adds them to one turn. O(words + phrases x length).
    public static func mentionsDesktop(_ words: String) -> Bool {
        let tokens = tokens(words)
        return !launchesAnApp(tokens) && mentionsDesktop(tokens)
    }

    private static let schedulingPhrases = ["remind me", "follow up", "follow-up", "check back", "ping me", "nudge me", "every morning", "every day", "every evening", "every week", "every hour", "schedule", "routine", "in an hour", "in a few minutes",
                                             "set a reminder", "timer", "alarm", "wake me", "don't forget", "dont forget"]
    private static let relativeTime = #"\bin \d+ ?(sec|second|min|minute|hour|hr|day)s?\b"#

    /// Whether the message asks Rick to do something later or on a repeat, so `schedule` is worth a place in the prompt. O(words + phrases x length).
    public static func mentionsScheduling(_ words: String) -> Bool { mentions(schedulingPhrases, in: words) || words.range(of: relativeTime, options: [.regularExpression, .caseInsensitive]) != nil }

    private static func mentions(_ phrases: [String], in words: String) -> Bool {
        let text = " " + tokens(words).joined(separator: " ") + " "
        return phrases.contains { text.contains(" \($0) ") }
    }

    /// The part of a user message the person wrote: no attached file text and no card data.
    public static func typedWords(of message: NeutralMessage) -> String {
        message.content.typedWords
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
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            if ["this", "these"].contains(token), screenNouns.contains(next) || screenNouns.contains(String(next.dropLast())) { return true }
            if token == "type", index == 0 || typeLeads.contains(tokens[index - 1]) { return true }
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
