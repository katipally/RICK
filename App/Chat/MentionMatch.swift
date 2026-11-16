import Foundation

/// One thing the `@` list can offer, or the `/` list: both draw the same rows.
struct MentionItem: Identifiable, Equatable {
    enum Group: String, CaseIterable {
        case files = "Files", skills = "Skills", attachments = "Attachments", apps = "Apps", people = "People", photos = "Photos", windows = "Windows", commands = "Commands"
        var title: String {
            switch self {
            case .files: String(localized: "Files", comment: "Mention list group")
            case .skills: String(localized: "Skills", comment: "Mention list group")
            case .attachments: String(localized: "Attachments", comment: "Mention list group")
            case .apps: String(localized: "Apps", comment: "Mention list group")
            case .people: String(localized: "People", comment: "Mention list group")
            case .photos: String(localized: "Photos", comment: "Mention list group")
            case .windows: String(localized: "Windows", comment: "Mention list group")
            case .commands: String(localized: "Commands", comment: "Group of the list that `/` opens at the start of the composer")
            }
        }
    }
    /// A category that needs the user's permission shows a row that asks for it, or says it was refused, in place of results.
    enum Access: Equatable { case ready, needsAccess, denied }
    let group: Group
    /// What is shown and matched: a file, app, person or window name, or a skill name.
    let title: String
    /// Where a file or app lives, what a skill does, or what tells two rows of one name apart.
    let detail: String
    /// What accepting the row needs to find its subject again: a saved attachment, contact, photo or window.
    var ref = ""
    var access = Access.ready
    /// For a file found inside its text: the passage that matched.
    var snippet: String?
    /// Found by what the file says or means, which its name may not show.
    var viaContent = false
    var id: String { "\(group.rawValue)/\(title)/\(detail)" + (ref.isEmpty ? "" : "/\(ref)") }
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
    /// 0 for a prefix, 1 at a word start, 2 inside a word, `contentRank` for a file found only by its content, -1 for a row that asks for access.
    let rank: Int
    var id: String { item.id }
}

enum MentionMatcher {
    static let perGroup = 8
    /// Rows a group may show that matched no part of the name, so name matches are never crowded out.
    static let contentRows = 3
    static let contentRank = 3

    /// Items that match `query`, grouped in `MentionItem.Group` order, best first within each group and capped per group.
    /// A row asking for access has no name to match, so it shows for an empty query or one that starts the group's name, and leads its group.
    /// A file found by its content skips the name filter and follows the name matches in the order the index gave it, at most `contentRows` of them.
    static func rows(for query: String, in items: [MentionItem]) -> [MentionRow] {
        var seen = Set<String>()
        return MentionItem.Group.allCases.flatMap { group in
            let rows = items.filter { $0.group == group && seen.insert($0.id).inserted }
                .compactMap { item -> MentionRow? in
                    guard item.access == .ready else {
                        return query.isEmpty || group.rawValue.lowercased().hasPrefix(query.lowercased()) ? MentionRow(item: item, match: item.title.startIndex..<item.title.startIndex, rank: -1) : nil
                    }
                    if let hit = hit(item.title, query) { return MentionRow(item: item, match: hit.range, rank: hit.rank) }
                    return item.viaContent ? MentionRow(item: item, match: item.title.startIndex..<item.title.startIndex, rank: contentRank) : nil
                }
            let named = rows.filter { $0.rank != contentRank }.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.item.title.localizedCaseInsensitiveCompare($1.item.title) == .orderedAscending }
            return (named + rows.filter { $0.rank == contentRank }.prefix(contentRows)).prefix(perGroup)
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
