import RLink

/// The `@` token at the end of a draft: the text before it and what was typed after the `@`. An `@` inside a word, like an email address, is not a token.
struct MentionDraft: Equatable {
    let head: String
    let query: String

    init?(_ text: String) {
        let start = text.lastIndex(where: \.isWhitespace).map(text.index(after:)) ?? text.startIndex
        let token = text[start...]
        guard token.first == "@" else { return nil }
        head = String(text[..<start]); query = String(token.dropFirst())
    }

    func applying(_ mention: LinkMention) -> String { head + mention.insert + " " }
}
