import Foundation

/// The person's own explicit asks about memory, caught in code before any model reads the message: "remember (that) X", "from now on X", "call me X", "forget (about) X".
/// A remember or a rule is saved as confirmed with the message as its quote, a name goes to the profile, and a forget lets go of the one fact it clearly names. No model call; `SecretGuard` still applies through the store.
/// Questions, reminders ("remember to"), phone calls ("call me back") and the bare "forget it" are not memory and are left to the model.
public enum MemoryCapture {
    public enum Ask: Sendable, Equatable { case remember(String), rule(String), name(String), forget(String) }

    private static let lead = #"^(?:(?:hey |ok |okay )?rick[,:]?\s+)?(?:please\s+)?"#
    private static let rememberShape = NSRegularExpression.constant(lead + #"(?:remember|note|keep in mind|don'?t forget)(?:\s+that)?[,:]?\s+(?!to\s|when\s|what\s|how\s|if\s|whether\s|who\s|where\s|why\s|which\s)(.+)$"#, options: .caseInsensitive)
    private static let ruleShape = NSRegularExpression.constant(lead + #"(?:from now on|going forward|from here on)[,:]?\s+(.+)$"#, options: .caseInsensitive)
    private static let nameShape = NSRegularExpression.constant(lead + #"call me\s+(?!back\b|later\b|tomorrow\b|tonight\b|today\b|now\b|at\b|in\b|on\b|when\b|if\b|after\b|before\b)([\p{L}][\p{L}'.\- ]{0,39})[.!]?$"#, options: .caseInsensitive)
    private static let forgetShape = NSRegularExpression.constant(lead + #"forget(?:\s+about)?(?:\s+that)?\s+(?!it\b|this\b|that\b|about it\b)(.+)$"#, options: .caseInsensitive)
    /// First-person words a remembered sentence is rewritten from, so the fact reads as about the user. Lowercased keys.
    private static let person: [String: String] = ["i": "the user", "i'm": "the user is", "im": "the user is", "i've": "the user has", "i'd": "the user would", "i'll": "the user will",
                                                   "my": "the user's", "me": "the user", "mine": "the user's", "myself": "the user"]

    /// The ask in one message of the person's, or nil. A question or a message of several lines is never one. O(length).
    public static func ask(in words: String) -> Ask? {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("\n"), !text.hasSuffix("?") else { return nil }
        func captured(_ shape: NSRegularExpression) -> String? {
            guard let match = shape.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let range = Range(match.range(at: 1), in: text) else { return nil }
            let found = text[range].trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            return found.isEmpty ? nil : found
        }
        if let name = captured(nameShape) { return .name(name) }
        if let rule = captured(ruleShape) { return .rule(rule) }
        if let fact = captured(rememberShape) { return .remember(fact) }
        return captured(forgetShape).map(Ask.forget)
    }

    /// `words` rewritten about the user, as one sentence: "my sister is Mia" becomes "The user's sister is Mia." O(length).
    static func aboutTheUser(_ words: String) -> String {
        var said = words.split(separator: " ").map { word -> String in
            let bare = word.lowercased().trimmingCharacters(in: .punctuationCharacters)
            guard let replaced = person[bare.replacingOccurrences(of: "’", with: "'")] else { return String(word) }
            return replaced + String(word.reversed().prefix { $0.isPunctuation }.reversed())
        }.joined(separator: " ").replacingOccurrences(of: "the user am ", with: "the user is ")
        said = said.prefix(1).uppercased() + said.dropFirst()
        return said.last.map { ".!".contains($0) } == true ? said : said + "."
    }

    /// Acts on the ask in `words`, if there is one: saves, renames or forgets, and returns a line for the turn's context saying what was done, so the model neither repeats the save nor announces it twice.
    /// Nil when there was nothing to do or the store refused it (a secret, too long), which leaves it to the model. `writer` should carry the message id.
    public static func apply(_ words: String, to store: MemoryStore, writer: MemoryWriter, device: String) async -> String? {
        do {
            switch ask(in: words) {
            case .remember(let fact):
                let saved = try await store.remember(aboutTheUser(fact), source: words, origin: "chat", writer: writer)
                return note("saved to memory: \(saved.text)")
            case .rule(let rule):
                let saved = try await store.remember("From now on, the user wants: \(rule.prefix(1).lowercased() + rule.dropFirst()).", source: words, origin: "chat", kind: .preference, writer: writer)
                return note("saved to memory: \(saved.text)")
            case .name(let name):
                try await store.updateProfile("Call me: \(name)")
                return note("saved to the profile: Call me: \(name)")
            case .forget(let what):
                // No card asks first here, so only a fact that holds most of the words asked about goes; anything less is the model's to sort out with the person.
                let found = await store.forgetCandidates(what)
                guard found.count == 1, MemorySuggestions.isGrounded(what, in: found[0].text) else { return nil }
                let gone = try await store.forget(id: found[0].id, reason: "You asked to forget it.", device: device)
                return note("forgot: \(gone.text)")
            case nil: return nil
            }
        } catch {
            RickLog.info("Memory left an explicit ask to the model: \(error.localizedDescription)")
            return nil
        }
    }

    private static func note(_ done: String) -> String { "Rick already \(done). Do not save it again; acknowledge it in a word." }
}
