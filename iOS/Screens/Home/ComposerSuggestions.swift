import RCore
import RDesign
import RPhone
import SwiftUI

/// What the field's text asks the composer to suggest: the command list for a leading `/`, the mention list for a trailing `@`.
enum ComposerTrigger: Equatable {
    case command(query: String)
    case mention(head: String, query: String)

    private static let longestCommand = 24

    var query: String {
        switch self {
        case .command(let query), .mention(_, let query): query
        }
    }

    /// The `/` word is the whole text, so a path or a sentence that starts with a slash is only text. The `@` token is the text after the last whitespace, so an email never triggers. O(length).
    init?(text: String) {
        if text.first == "/", text.utf8.count <= Self.longestCommand + 1, text.dropFirst().allSatisfy(\.isLetter) {
            self = .command(query: String(text.dropFirst()))
            return
        }
        let start = text.lastIndex(where: \.isWhitespace).map(text.index(after:)) ?? text.startIndex
        guard text[start...].first == "@" else { return nil }
        self = .mention(head: String(text[..<start]), query: String(text[start...].dropFirst()))
    }
}

/// A `/` command the phone can run: each opens something that already exists in the app.
enum PhoneCommand: String, CaseIterable, Equatable {
    case chat, routines, goals, memory, browser, mac, screen, settings, clear

    var title: String {
        switch self {
        case .chat: String(localized: "New side chat", comment: "Name of the /chat command in the list that `/` opens")
        case .routines: String(localized: "Routines", comment: "Name of the /routines command in the list that `/` opens")
        case .goals: String(localized: "Goals", comment: "Name of the /goals command in the list that `/` opens")
        case .memory: String(localized: "Memory", comment: "Name of the /memory command in the list that `/` opens")
        case .browser: String(localized: "Browser", comment: "Name of the /browser command in the list that `/` opens")
        case .mac: String(localized: "Your Mac", comment: "Name of the /mac command in the list that `/` opens")
        case .screen: String(localized: "View screen", comment: "Name of the /screen command in the list that `/` opens")
        case .settings: String(localized: "Settings", comment: "Name of the /settings command in the list that `/` opens")
        case .clear: String(localized: "Clear reply", comment: "Name of the /clear command in the list that `/` opens")
        }
    }

    var detail: String {
        switch self {
        case .chat: String(localized: "Start a chat beside this one", comment: "What the /chat command does")
        case .routines: String(localized: "What Rick does on a schedule", comment: "What the /routines command does")
        case .goals: String(localized: "What Rick is working toward", comment: "What the /goals command does")
        case .memory: String(localized: "What Rick remembers", comment: "What the /memory command does")
        case .browser: String(localized: "Watch the page Rick has open", comment: "What the /browser command does")
        case .mac: String(localized: "Your Mac and what it is doing", comment: "What the /mac command does")
        case .screen: String(localized: "See your Mac's screen", comment: "What the /screen command does")
        case .settings: String(localized: "Model, voice and devices", comment: "What the /settings command does")
        case .clear: String(localized: "Stop answering the quoted message", comment: "What the /clear command does")
        }
    }

    var symbol: String {
        switch self {
        case .chat: "square.and.pencil"
        case .routines: "checklist"
        case .goals: "target"
        case .memory: "brain.head.profile"
        case .browser: "safari"
        case .mac: "macbook"
        case .screen: "display"
        case .settings: "gearshape"
        case .clear: "xmark.circle"
        }
    }
}

/// One row of the suggestion list.
struct ComposerSuggestion: Identifiable, Equatable {
    enum Pick: Equatable {
        case command(PhoneCommand)
        case mention(Mention)
    }

    let title: String
    let detail: String
    let symbol: String
    let pick: Pick
    var id: String { symbol + title }

    /// What the phone can hand to the model as a chip. The Mac is the one thing a message can name that the model acts on.
    private static let mac = Mention(kind: .app, name: "Mac", text: "Use my Mac")

    /// Commands whose name or title starts with `query` first, then those that hold it. Stable, so the list does not shuffle as it narrows. O(commands).
    static func commands(matching query: String, replying: Bool, canViewScreen: Bool) -> [ComposerSuggestion] {
        let found = PhoneCommand.allCases.compactMap { command -> (rank: Int, row: ComposerSuggestion)? in
            if command == .clear, !replying { return nil }
            if command == .screen, !canViewScreen { return nil }
            let rank = query.isEmpty ? 0 : [command.rawValue, command.title].compactMap { rankOf($0, query) }.min()
            return rank.map { ($0, ComposerSuggestion(title: "/" + command.rawValue, detail: command.title + ": " + command.detail, symbol: command.symbol, pick: .command(command))) }
        }
        return found.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.row)
    }

    static func mentions(matching query: String) -> [ComposerSuggestion] {
        guard query.isEmpty || rankOf(mac.name, query) != nil else { return [] }
        return [ComposerSuggestion(title: "@" + mac.name, detail: String(localized: "Hand this to your Mac", comment: "What mentioning the Mac does"), symbol: "macbook", pick: .mention(mac))]
    }

    private static func rankOf(_ title: String, _ query: String) -> Int? {
        guard let range = title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        return range.lowerBound == title.startIndex ? 0 : 1
    }
}

/// The list above the field: glass, a few rows, the highlighted one for a hardware keyboard. It shows as many rows as the screen can spare, so it never covers the transcript.
struct SuggestionList: View {
    let rows: [ComposerSuggestion]
    let highlighted: Int
    let pick: (ComposerSuggestion) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Rectangle().fill(Color.rickStroke).frame(height: RickSize.hairline) }
                Button { pick(row) } label: {
                    HStack(spacing: RickSpacing.md) {
                        Image(systemName: row.symbol).font(.rickBody).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: row.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                            Text(verbatim: row.detail).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, RickSpacing.lg)
                    .padding(.vertical, RickSpacing.xs)
                    .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget, alignment: .leading)
                    .background(index == highlighted ? Color.rickSurfaceActive : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: row.title + ", " + row.detail))
                .accessibilityAddTraits(index == highlighted ? .isSelected : [])
            }
        }
        .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
