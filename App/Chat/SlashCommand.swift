import Foundation
import RCore
import RStore

/// A command the composer's `/` list offers. The list, the parser and the opener all read `all`, so another command is one entry here and one case in the composer that opens it.
struct SlashCommand: Equatable {
    let name: String
    let detail: String

    static let routine = SlashCommand(name: "routine", detail: String(localized: "Remind you or have Rick do something on a schedule", comment: "What the /routine command does, in the list that `/` opens"))
    static let reply = SlashCommand(name: "reply", detail: String(localized: "Draft a reply in the field you are using", comment: "What the /reply command does, in the list that `/` opens"))
    static let proofread = SlashCommand(name: "proofread", detail: String(localized: "Fix spelling and grammar in the selected text", comment: "What the /proofread command does, in the list that `/` opens"))
    static let explain = SlashCommand(name: "explain", detail: String(localized: "Walk across your screen and point at each part", comment: "What the /explain command does, in the list that `/` opens"))
    static let all = [routine, reply, proofread, explain]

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

/// What the `/routine` form holds, and the `schedule add` call it stands for. Creating runs that call through the gate with no model turn, as a card's button does.
struct RoutineSlashForm: Equatable {
    enum Pattern: String, CaseIterable, Identifiable {
        case daily, weekdays, weekly
        var id: String { rawValue }
        var title: String {
            switch self {
            case .daily: String(localized: "Every day", comment: "Routine form: repeat pattern")
            case .weekdays: String(localized: "Weekdays", comment: "Routine form: repeat pattern")
            case .weekly: String(localized: "Weekly", comment: "Routine form: repeat pattern")
            }
        }
    }

    var what = ""
    var when = Date.now.addingTimeInterval(3600)
    var repeats = false
    var pattern = Pattern.daily
    /// Remind surfaces a notice; run has Rick do `what` each time, and asks the person every time.
    var runs = false

    var canCreate: Bool { !what.allSatisfy(\.isWhitespace) }

    /// What the chat shows as the person's line: the command and its words, so the next turn reads what was set up.
    var line: String { "/routine " + what.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// `when` is read in `calendar`'s zone, which is the tool's own, and the date of a weekly repeat is the day it first runs.
    func action(calendar: Calendar = .current) -> WidgetAction {
        let words = what.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String((words.split(whereSeparator: \.isNewline).first ?? "").prefix(runs ? RoutineStore.maxName : RoutineStore.maxTitle))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: when)
        var args: [String: WidgetAction.Value] = [
            "action": "add", "does": .text(runs ? "run" : "remind"), "title": .text(name),
            "when": .text(String(format: "%04d-%02d-%02dT%02d:%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)),
        ]
        if repeats { args["repeats"] = .text(pattern.rawValue) }
        if runs || words != name { args["note"] = .text(runs ? words : String(words.prefix(RoutineStore.maxWhy))) }
        return WidgetAction(tool: "schedule", args: args)
    }
}
