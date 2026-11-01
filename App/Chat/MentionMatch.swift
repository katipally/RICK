import Foundation

/// One thing the `@` list can offer.
struct MentionItem: Identifiable, Equatable {
    enum Group: String, CaseIterable { case files = "Files", skills = "Skills", apps = "Apps" }
    let group: Group
    /// What is shown and matched: a file or app name, or a skill name.
    let title: String
    /// Where a file or app lives, or what a skill does.
    let detail: String
    var id: String { "\(group.rawValue)/\(title)/\(detail)" }
}

/// The `@` token at the end of the draft: the text before it and the query after the `@`.
struct MentionTrigger: Equatable {
    let head: String
    let query: String

    /// The token is the text after the last whitespace, so an `@` never starts inside a word and an email never triggers.
    static func parse(_ text: String) -> MentionTrigger? {
        let start = text.lastIndex(where: \.isWhitespace).map(text.index(after:)) ?? text.startIndex
        let token = text[start...]
        guard token.first == "@" else { return nil }
        return MentionTrigger(head: String(text[..<start]), query: String(token.dropFirst()))
    }

    /// Typing or deleting inside one token keeps it; another head or a rewritten query is a new token.
    func isSameToken(as other: MentionTrigger) -> Bool {
        head == other.head && (query.hasPrefix(other.query) || other.query.hasPrefix(query))
    }
}

struct MentionRow: Identifiable, Equatable {
    let item: MentionItem
    /// The part of the title the query matched; empty when there is no query.
    let match: Range<String.Index>
    /// 0 for a prefix, 1 at a word start, 2 inside a word.
    let rank: Int
    var id: String { item.id }
}

enum MentionMatcher {
    static let perGroup = 8

    /// Items that match `query`, grouped in `MentionItem.Group` order, best first within each group and capped per group.
    static func rows(for query: String, in items: [MentionItem]) -> [MentionRow] {
        var seen = Set<String>()
        return MentionItem.Group.allCases.flatMap { group in
            items.filter { $0.group == group && seen.insert($0.id).inserted }
                .compactMap { item in hit(item.title, query).map { MentionRow(item: item, match: $0.range, rank: $0.rank) } }
                .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.item.title.localizedCaseInsensitiveCompare($1.item.title) == .orderedAscending }
                .prefix(perGroup)
        }
    }

    /// Return picks the highlighted row for a typed query, since `@rea` then Return is the usual way to mention, and for a row the user chose.
    /// A bare `@` with no choice sends: the user has not asked for anything yet.
    static func returnAccepts(query: String, chosen: Bool) -> Bool { chosen || !query.isEmpty }

    /// Where `query` sits in `title`, ignoring case and accents.
    static func hit(_ title: String, _ query: String) -> (rank: Int, range: Range<String.Index>)? {
        guard !query.isEmpty else { return (0, title.startIndex..<title.startIndex) }
        guard let range = title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        guard range.lowerBound != title.startIndex else { return (0, range) }
        let before = title[title.index(before: range.lowerBound)]
        return (before.isLetter || before.isNumber ? 2 : 1, range)
    }
}
