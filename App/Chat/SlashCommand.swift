import Foundation
import RCore

/// A command the composer's `/` list offers. The list, the parser and the opener all read `all`, so another command is one entry here and one case in the composer that opens it.
struct SlashCommand: Equatable {
    let name: String
    let detail: String

    static let reply = SlashCommand(name: "reply", detail: String(localized: "Draft a reply in the field you are using", comment: "What the /reply command does, in the list that `/` opens"))
    static let proofread = SlashCommand(name: "proofread", detail: String(localized: "Fix spelling and grammar in the selected text", comment: "What the /proofread command does, in the list that `/` opens"))
    static let explain = SlashCommand(name: "explain", detail: String(localized: "Walk across your screen and point at each part", comment: "What the /explain command does, in the list that `/` opens"))
    static let all = [reply, proofread, explain]

    /// The rows the shared picker draws for `query`: the matched letters of each name, best first.
    static func rows(for query: String) -> [MentionRow] {
        MentionMatcher.rows(for: query, in: all.map { MentionItem(group: .commands, title: "/" + $0.name, detail: $0.detail) })
    }

    static func command(for row: MentionRow) -> SlashCommand? { all.first { "/" + $0.name == row.item.title } }
}

/// A `/` first in an empty composer, which opens the command list. The whole draft is the command word, letters after the slash and nothing more,
/// so a path, `//`, a slash with a space or text after it, a chip, or a long run is only text and is sent as typed.
struct SlashTrigger: Equatable {
    static let longest = 24
    let query: String

    static func parse(_ draft: [ComposerSegment]) -> SlashTrigger? {
        let parts = draft.normalized
        guard parts.count == 1, case .text(let text) = parts[0], text.utf8.count <= longest + 1, text.first == "/" else { return nil }
        let word = text.dropFirst()
        return word.allSatisfy(\.isLetter) ? SlashTrigger(query: String(word)) : nil
    }

    /// Typing or deleting inside one word keeps it; a rewritten word is a new one.
    func isSameToken(as other: SlashTrigger) -> Bool { query.hasPrefix(other.query) || other.query.hasPrefix(query) }
}
