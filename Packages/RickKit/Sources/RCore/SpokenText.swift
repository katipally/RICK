import Foundation
import RHome

/// What a person said to a read-back. Only a whole utterance that is exactly one approving word approves; "no, confirm" and "yes no" are unclear.
public enum SpokenAnswer: Equatable, Sendable {
    case confirm, deny, unclear

    private static let approving: Set<String> = ["confirm", "yes", "approve"]
    private static let denying: Set<String> = ["deny", "no", "stop", "cancel"]

    public init(heard: String) {
        var said = heard.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = said.last, last.isPunctuation || last.isWhitespace { said.removeLast() }
        self = Self.approving.contains(said) ? .confirm : Self.denying.contains(said) ? .deny : .unclear
    }
}

/// Rewrites text for the ear: no secrets, no full paths, no web addresses beyond the host, no markup, and a bounded length.
public enum SpokenText {
    public struct Line: Equatable, Sendable {
        public var text: String
        /// False when something was hidden or cut, so what was heard is not everything that will happen.
        public var complete: Bool
    }

    private static let url = try! NSRegularExpression(pattern: #"https?://[^\s'"<>)\]]+"#)
    private static let path = try! NSRegularExpression(pattern: #"(?<![\w.])(?:~|\.{1,2})?(?:/[^/\s'"`,;)\]]+)+/?"#)
    private static let link = try! NSRegularExpression(pattern: #"\[([^\]]*)\]\([^)]*\)"#)
    private static let fence = try! NSRegularExpression(pattern: "```.*?```", options: [.dotMatchesLineSeparators])
    private static let marks = try! NSRegularExpression(pattern: #"(?m)^\s*(?:[-*+>]|#{1,6}|\d+\.)\s+|[`*_]{1,3}"#)

    /// Replaces each match with `with(whole match, group 1)`. Back to front, so earlier ranges stay valid. O(n).
    private static func replace(_ expression: NSRegularExpression, in text: String, _ with: (String, String) -> String) -> String {
        var out = text
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let group = match.numberOfRanges > 1 ? Range(match.range(at: 1), in: text).map { String(text[$0]) } : nil
            out.replaceSubrange(range, with: with(String(text[range]), group ?? ""))
        }
        return out
    }

    private static let destinations = ["to ", "into ", "as ", "write ", "save ", "create ", "overwrite "]

    /// A folder or file under `home` said from the home folder down, so two folders with the same name are told apart. Nil when it is elsewhere or too deep to say.
    private static func fromHome(_ path: String, home: String) -> String? {
        let below = path.hasPrefix("~/") ? path.dropFirst(2) : path.hasPrefix(home + "/") ? path.dropFirst(home.count + 1) : nil
        guard let parts = below?.split(separator: "/"), !parts.isEmpty, parts.count <= 5, !parts.contains(where: { $0.hasPrefix(".") }) else { return nil }
        return (["home"] + parts).joined(separator: ", ")
    }

    /// One line of prose made safe to say. A path where something will be put is said from the home folder down; when that cannot be said whole the line is incomplete.
    /// O(n) in the line length.
    static func speakable(_ line: String, home: String = NSHomeDirectory()) -> Line {
        let words = line.split(separator: " ", omittingEmptySubsequences: false).map { SecretGuard.looksSecret(String($0)) ? nil : String($0) }
        var text = words.map { $0 ?? "a hidden value" }.joined(separator: " ")
        if SecretGuard.looksSecret(text) { return Line(text: "something I will not read aloud", complete: false) }
        text = replace(url, in: text) { whole, _ in URL(string: whole)?.host ?? "a link" }
        let puts = destinations.contains { text.lowercased().hasPrefix($0) }
        var whole = !words.contains { $0 == nil }
        text = replace(path, in: text) { found, _ in
            let last = found.split(separator: "/").last.map(String.init) ?? "a folder"
            guard puts else { return last }
            if let said = fromHome(found, home: home) { return said }
            whole = false
            return last
        }
        return Line(text: text, complete: whole)
    }

    private static func clip(_ text: String, to limit: Int) -> (text: String, cut: Bool) {
        guard text.count > limit else { return (text, false) }
        let head = text.prefix(limit)
        return (String(head.lastIndex(where: \.isWhitespace).map { head[..<$0] } ?? head).trimmingCharacters(in: .whitespaces), true)
    }

    /// What Rick says before it listens for a yes: every line of the card up to its first blank line, so the command, recipient or destination is heard,
    /// not only the title. Text after the blank line (a mail body, file contents) stays on screen. Code over several lines is never read, so it cannot be approved by voice.
    /// A routine's prompt will run later on its own, and nothing to read is nothing to approve, so neither is approved by voice. It never says a secret or a full path.
    public static func readBack(tool: String, action: String, summary: String, key: String, limit: Int = 240, home: String = NSHomeDirectory()) -> Line {
        let lines = (summary.components(separatedBy: "\n\n").first ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let parts = lines.map { speakable($0, home: home) }
        let verbatim = lines.first?.hasSuffix(":") == true && lines.count > 2
        let spoken = Line(text: parts.reduce("") { $0.isEmpty ? $1.text : $0 + ($0.hasSuffix(":") ? " " : ". ") + $1.text },
                          complete: !lines.isEmpty && parts.allSatisfy(\.complete) && !verbatim && lines.last?.hasSuffix("…") != true && tool != "routines" && !(tool == "claude" && action == "edit"))
        let clipped = clip(spoken.text, to: limit)
        let body = clipped.text.trimmingCharacters(in: CharacterSet(charactersIn: ".:; "))
        guard spoken.complete, !clipped.cut else {
            return Line(text: "\(body.isEmpty ? "" : body + ", and more. ")I cannot read all of this aloud, so check the screen. Hold \(key) and say deny to stop it.", complete: false)
        }
        return Line(text: "\(body). Hold \(key) and say confirm, or say deny.", complete: true)
    }

    /// A reply as it is said: code blocks and links shortened, markup dropped, secrets and paths removed, long replies cut with a pointer to the screen. Nil when nothing is left.
    public static func reply(_ text: String, limit: Int = 600) -> String? {
        var plain = replace(fence, in: text) { _, _ in " a code block " }
        plain = replace(link, in: plain) { _, label in label }
        plain = replace(marks, in: plain) { _, _ in "" }
        let sentence = plain.split(separator: "\n").map { speakable($0.trimmingCharacters(in: .whitespaces)).text }.filter { !$0.isEmpty }.joined(separator: ". ")
        let clipped = clip(sentence, to: limit)
        guard !clipped.text.isEmpty else { return nil }
        return clipped.cut ? clipped.text + ". The rest is on screen." : clipped.text
    }
}
