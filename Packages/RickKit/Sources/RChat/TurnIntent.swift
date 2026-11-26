import Foundation

/// What one user message is for, decided once per turn from the words the person typed. It only chooses the notes a turn adds
/// (the screen hint, the desktop guidance, skill hints); it never touches the tool list, which depends on the window alone.
public enum TurnIntent: Sendable, Equatable {
    case task, desktop

    /// The tools that read or act on the Mac's apps and screen.
    public static let desktopTools = DriverToolNames.all.union(["desktop_worker", "board", "walkthrough"])

    /// Apps by name, which a launch is not about the screen for. "Open the browser" and "start Xcode" name an app without needing a list of them.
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
    private static let desktopPhrases = ["on screen", "looking at", "look at this", "can you see", "do you see", "see this", "fill out", "fill in", "text field", "the field", "the form", "the tab", "this tab", "new tab"].wholeWords
    /// An app named here is an entry in Rick's own approval list, not an app to drive.
    private static let approvalPhrases = ["always allow", "never allow", "always allowed", "never allowed"]
    private static let approvalWords = approvalPhrases.wholeWords

    /// One message, tokenized once and reused by every question asked of it. A word is letters and digits with inner apostrophes and hyphens, so "don't" and "follow-up" stay whole and a quote or dash at the edge goes.
    public struct Words: Sendable, ExpressibleByStringLiteral {
        let text: String
        let tokens: [String]
        /// The tokens with a space on each side, so a phrase held the same way matches whole words only.
        let padded: String
        /// Whether the message is about the screen or an app's controls. A plain launch ("open Safari") is not.
        let mentionsDesktop: Bool
        /// What follows a launch verb when the rest is not about the screen, else empty.
        fileprivate let launchTarget: [String]

        public init(_ text: String) {
            self.text = text
            tokens = text.lowercased().split { !$0.isLetter && !$0.isNumber && !"'\u{2019}-".contains($0) }
                .map { $0.replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: ["'", "-"]) }.filter { !$0.isEmpty }
            padded = " " + tokens.joined(separator: " ") + " "
            let quiet = approvalWords.contains(where: padded.contains)
            let phrased = desktopPhrases.contains(where: padded.contains)
            let rest = tokens.first.map(launchVerbs.contains) == true ? Array(tokens.dropFirst()) : nil
            let launches = rest.map { quiet || !phrased && !TurnIntent.drives($0, ignoring: appWords) } ?? false
            launchTarget = launches ? rest ?? [] : []
            mentionsDesktop = !quiet && !launches && (phrased || TurnIntent.drives(tokens))
        }
        public init(stringLiteral text: String) { self.init(text) }

        func says(_ phrases: [String]) -> Bool { phrases.contains(where: padded.contains) }
    }

    /// The apps running or installed, ready to look for in a message. Build once per turn and reuse for every message of it.
    public struct AppNames: Sendable, ExpressibleByArrayLiteral {
        /// What in a message names a running app. A one-word name is often an ordinary word ("notes", "hey", "mail"), so it counts only inside a phrase about using the app.
        fileprivate let phrases: [String]
        /// Every app a launch may name, whole.
        fileprivate let launchable: [String]

        /// `running` apps make naming one desktop work; `installed` ones are only something a launch may start. O(total length of the names).
        public init(_ running: [String], installed: [String] = []) { self.init(running, installed: InstalledNames(installed)) }

        /// The installed apps, tokenized once, so a turn does not tokenize hundreds of names that change only when an app is installed or removed.
        public struct InstalledNames: Sendable {
            fileprivate let phrases: [String]
            public init(_ names: [String]) { phrases = names.map { Words($0).tokens.joined(separator: " ") }.filter { !$0.isEmpty }.wholeWords }
        }

        public init(_ running: [String], installed: InstalledNames) {
            let names = running.map { Words($0).tokens.joined(separator: " ") }.filter { !$0.isEmpty }
            phrases = names.filter { !toolApps.contains($0) }.flatMap { name in name.contains(" ") ? [name] : ["in \(name)", "\(name) app", "the \(name) window", "open \(name)", "use \(name)", "switch to \(name)"] }.wholeWords
            launchable = names.wholeWords + installed.phrases
        }
        public init(arrayLiteral names: String...) { self.init(names) }

        /// O(phrases x length of the message).
        fileprivate func named(in words: Words) -> Bool { words.says(phrases) }

        /// Whether the words after a launch verb start with an app's name or a word that is an app by itself. O(apps).
        fileprivate func opens(_ target: [String]) -> Bool {
            let named = target.first == "the" ? Array(target.dropFirst()) : target
            guard let first = named.first else { return false }
            let padded = " " + named.joined(separator: " ") + " "
            return appWords.contains(first) || launchable.contains(where: padded.hasPrefix)
        }
    }

    /// `desktop` is for a caller that already knows the turn is desktop work, such as a picked skill. `history` is the conversation so far.
    /// `apps` are the apps running now: using one ("make the title bold in Notion") is desktop work.
    /// Desktop words win, then a running app, then a conversation whose last two turns used a desktop tool; everything else is a task.
    public static func classify(_ words: Words, history: [NeutralMessage] = [], desktop: Bool = false, apps: AppNames = []) -> TurnIntent {
        if desktop { return .desktop }
        if launchesAnApp(words, apps: apps) { return .task }
        if words.mentionsDesktop { return .desktop }
        if apps.named(in: words) { return .desktop }
        return continuesDesktopWork(history) ? .desktop : .task
    }

    public static func classify(_ words: String, history: [NeutralMessage] = [], desktop: Bool = false, apps: AppNames = []) -> TurnIntent {
        classify(Words(words), history: history, desktop: desktop, apps: apps)
    }

    /// Turn context for a message that only starts or quits an app. The apps tool is usually loaded with find, and launch_app would also work but is the fallback.
    public static let appNote = "Call apps to open or quit an app; if apps is not listed, call find with \"open app\". Use launch_app when you will then act inside the app."

    /// Whether the message only starts or quits an app, such as "open Safari": a launch verb, then an app, then nothing about the screen. Clicking or typing in the app is still desktop work.
    public static func launchesAnApp(_ words: Words, apps: AppNames) -> Bool { apps.opens(words.launchTarget) }

    /// Words that point at something the person sees, so a message holding one may need the screen even when no desktop word is in it.
    private static let pointing: Set<String> = ["this", "these", "here", "above", "below", "selected", "highlighted"]
    /// Ink the person asks for is aimed at the screen, so "circle the display" needs a fresh picture even with no noun a screen holds.
    private static let inkPhrases = ["circle the", "circle my", "underline the", "draw an arrow", "draw a box", "draw a circle", "draw a line", "highlight the"].wholeWords

    /// Whether a message plausibly needs a look at the screen: desktop work, a following turn of it, or words that point at something shown. "hi" and "what time is it" do not. `apps` are the running apps, so "bold the title in Notion" counts. O(message + history).
    public static func mayNeedScreen(_ words: Words, history: [NeutralMessage] = [], desktop: Bool = false, apps: AppNames = []) -> Bool {
        classify(words, history: history, desktop: desktop, apps: apps) == .desktop || words.tokens.contains(where: pointing.contains) || namesShownThing(words.tokens) || asksWhereOnScreen(words) || words.says(inkPhrases)
    }

    /// "what's that error", "those buttons": a distant pointing word right before something a screen holds. Spoken questions point this way as often as with "this".
    private static func namesShownThing(_ tokens: [String]) -> Bool {
        zip(tokens, tokens.dropFirst()).contains { ["that", "those"].contains($0) && (screenNouns.contains($1) || screenNouns.contains(String($1.dropLast()))) }
    }

    private static let locatePhrases = ["where is", "where's", "where are", "where do i find", "where can i find", "show me", "point to", "point at", "point out"].wholeWords
    /// Pointing is a request about the screen whatever it points at, so "point to the 7" needs no noun a screen holds.
    private static let pointPhrases = ["point to", "point at", "point out"].wholeWords
    /// Parts of a window a person asks to be shown, beyond the things "this" may mean.
    private static let controlNouns: Set<String> = ["key", "icon", "toggle", "checkbox", "slider", "column", "row", "sidebar", "toolbar", "dropdown", "switch", "option", "setting", "control", "panel", "pane", "cell", "label"]

    /// Controls that are named by what they set, with no "button" after them: "where is the font size".
    private static let settingNouns: Set<String> = ["size", "font", "color", "style", "alignment", "spacing"]

    /// "where is the percent button", "show me the sidebar": a request to be shown a part of the window, which holds a locating phrase and a noun a screen holds, or a pointing phrase. "where is Paris" has none. O(message).
    private static func asksWhereOnScreen(_ words: Words) -> Bool {
        words.says(pointPhrases) || words.says(locatePhrases) && words.tokens.contains { token in
            [token, String(token.dropLast())].contains { screenNouns.contains($0) || controlNouns.contains($0) || settingNouns.contains($0) || desktopWords.contains($0) }
        }
    }

    private static let leadingFiller: Set<String> = ["the", "a", "an", "my", "your", "this", "that", "these", "those", "me", "please", "where", "is", "are"]
    private static let phraseEnd: Set<String> = ["on", "in", "at", "of", "from", "for", "inside", "within", "here", "there"]
    private static let genericNouns = controlNouns.union(["button", "menu", "tab", "field", "link", "item", "bar"])
    private static let phraseWords = 4

    /// What a locating question asks for, as the label to look for on screen: "where is the percent button on my screen" gives "percent". Articles and generic nouns such as button or icon are left out,
    /// since a label rarely says them. Nil when the message is not a locating question, or only a generic noun is left, which no label can be found by. O(message).
    public static func locatedPhrase(_ words: Words) -> String? {
        guard asksWhereOnScreen(words), let found = locatePhrases.compactMap({ words.padded.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let asked = words.padded[found.upperBound...].split(separator: " ").prefix { !phraseEnd.contains(String($0)) }.map(String.init).drop { leadingFiller.contains($0) }
        let label = asked.filter { !genericNouns.contains($0) && !leadingFiller.contains($0) }.prefix(phraseWords)
        return label.isEmpty ? nil : label.joined(separator: " ")
    }

    private static let explainPhrases = ["explain my screen", "explain the screen", "explain this screen", "explain my window", "explain this window", "explain this page", "what am i looking at", "what's on my screen", "what is on my screen",
                                          "what's on the screen", "what is on the screen", "what's on this screen", "walk me through this screen", "walk me through my screen", "walk me through this window", "walk me through this page"].wholeWords

    /// Whether the message asks for a tour of the screen, so the reply goes through it part by part. O(phrases x length of the message).
    public static func explainsScreen(_ words: Words) -> Bool { words.says(explainPhrases) }

    /// The tools that change Rick itself.
    public static let selfControlTools: Set<String> = ["settings", "models", "connections", "meetings", "memory_edit"]

    private static func drives(_ tokens: [String], ignoring ignored: Set<String> = []) -> Bool {
        for (index, token) in tokens.enumerated() {
            let singular = token.hasSuffix("s") ? String(token.dropLast()) : token
            if (desktopWords.contains(token) && !ignored.contains(token)) || (desktopWords.contains(singular) && !ignored.contains(singular)) { return true }
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            if ["this", "these"].contains(token), screenNouns.contains(next) || screenNouns.contains(String(next.dropLast())) { return true }
            if token == "type", index == 0 || typeLeads.contains(tokens[index - 1]) { return true }
        }
        return false
    }

    /// A desktop tool finished in either of the two turns before this one, so a short follow-up such as "the second one" is still desktop work. O(messages).
    private static func continuesDesktopWork(_ history: [NeutralMessage]) -> Bool {
        let users = history.indices.filter { history[$0].role == .user }
        return history[(users.count > 2 ? users[users.count - 3] : 0)...].contains {
            $0.content.contains { if case .tool(let step) = $0 { step.status == .done && desktopTools.contains(step.name) } else { false } }
        }
    }
}
