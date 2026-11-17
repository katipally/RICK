import Foundation
import FoundationModels
import os

/// The silent floor under every outbound action. A recipient, number, address typed into a field, or attachment must come from what the person asked for
/// (their words, a routine's or task's text), a Contacts or file lookup for a name in those words, or the sender of the message being answered.
/// Anything else, including an address that only appeared on screen, on a web page, in mail or in a file, is refused with a reason the model reads and reports.
/// It never asks. Allowing what is known is stricter than refusing what is untrusted, so one set of trusted identifiers is enough: nothing untrusted is recorded.
/// A recipient entry that cannot be read as one plain address or number is refused too, so nothing escapes by being oddly written.
/// Covered: mail send, reply and forward (to, cc, bcc, attachments); messages send; scripts for Mail and Messages that send or name a buddy; mailto, sms, imessage, tel and facetime links
/// in automation, apps, shell and typed text; `shortcuts run` input; an address or `+` number typed with browse or computer, or pasted from a clipboard the turn wrote; and, in shell, the
/// addresses of `osascript`, `mail`-like and `curl`/`wget` commands, with the host of a `curl`/`wget` that sends data. A typed or shell link is held to its domain only when it carries a query or credentials,
/// so plain navigation and plain downloads still work. Best effort: the host cannot see which field a typed line lands in, nor what a shell script does inside a file it runs.
/// Drafts and links in a message body are not checked. Each check is O(arguments) hash lookups.
final class TrustLedger: Sendable {
    private struct State {
        var trusted: Set<String> = [], words: Set<String> = [], clipboard = ""
        var senders: [String: Set<String>] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private typealias Item = (key: String, shown: String)

    /// Words the person wrote. O(length).
    func learn(goal text: String) {
        let found = Self.identifiers(in: text), words = Self.words(text)
        state.withLock { $0.trusted.formUnion(found); $0.words.formUnion(words) }
    }

    /// What a task this turn starts begins from.
    var keys: Set<String> { state.withLock { $0.trusted } }

    /// Starts a task's ledger from the turn that started it and the person's own words, never from the brief the model wrote.
    func adopt(_ seed: TrustSeed) {
        learn(goal: seed.words)
        state.withLock { $0.trusted.formUnion(seed.keys) }
    }

    /// What a finished call adds. A lookup counts only for a name the goal used, so a page cannot steer Rick to another contact or file. O(result).
    func observe(_ name: String, _ arguments: GeneratedContent, result: String) {
        let (tool, args) = Self.unwrap(name, arguments)
        switch tool {
        case "contacts":
            if qualifies(args["query"]) { add(result) }
        case "memory":
            if args["action"] as? String == "search" { for line in result.split(separator: "\n") where line.hasSuffix(MemoryTrust.marker) { add(String(line.dropLast(MemoryTrust.marker.count))) } }
        case "resolve":
            let refs = args["refs"] as? [[String: Any]] ?? []
            for line in result.split(separator: "\n") {
                guard let number = Int(line.prefix { $0.isNumber }), refs.indices.contains(number - 1), let kind = refs[number - 1]["kind"] as? String, kind == "person" || kind == "file", qualifies(refs[number - 1]["text"], emptyAllowed: kind == "file"),
                      let arrow = line.range(of: " -> ") else { continue }
                // Only the best match was chosen; the alternatives after it are other people and files.
                let chosen = String(line[arrow.upperBound...]).components(separatedBy: " [")[0]
                if kind == "file" { addFiles(chosen) } else { add(chosen) }
            }
        case "files":
            switch args["action"] as? String {
            case "search": if qualifies(args["query"]) { addFiles(result) }
            case "list":
                if let folder = result.split(separator: "\n").first.map(String.init), folder.hasPrefix("/"), qualifies((folder as NSString).lastPathComponent) { state.withLock { $0.trusted.insert(Self.path(folder)) } }
            case "move":
                if let source = args["path"] as? String, let dest = args["dest"] as? String, holds(source) { state.withLock { $0.trusted.insert(Self.path(dest)) } }
            default: break
            }
        case "clipboard":
            if args["action"] as? String == "write", let text = args["text"] as? String { state.withLock { $0.clipboard = text } }
        case "mail":
            // The id is the row's last field and the sender its second; a subject or a display name can hold " | " and anyone's address.
            if args["action"] as? String == "read", let id = args["id"] as? String, let header = result.split(separator: "\n").dropFirst().first {
                let sender = Self.sender(in: header.components(separatedBy: " | ")[0])
                state.withLock { $0.senders[id] = sender }
            } else if args["action"] as? String == "inbox" {
                for row in result.split(separator: "\n") {
                    guard let anchor = row.range(of: " | id ", options: .backwards), row[anchor.upperBound...].allSatisfy(\.isNumber) else { continue }
                    let fields = row[..<anchor.lowerBound].components(separatedBy: " | ")
                    guard fields.count >= 2 else { continue }
                    let sender = Self.sender(in: fields[1])
                    state.withLock { $0.senders[String(row[anchor.upperBound...]), default: []].formUnion(sender) }
                }
            }
        default: break
        }
    }

    /// The reason a call must not run, or nil. Only the outbound calls are looked at.
    func violation(_ name: String, _ arguments: GeneratedContent) -> String? {
        let (tool, args) = Self.unwrap(name, arguments)
        var items: [Item] = [], paths: [String] = []
        let answering = args["action"] as? String == "reply" ? args["id"] as? String : nil
        let action = args["action"] as? String ?? ""
        let pasted = state.withLock { $0.clipboard }
        switch tool {
        case "mail":
            guard ["send", "reply", "forward"].contains(action) else { return nil }
            for field in ["to", "cc", "bcc"] {
                for entry in Recipient.entries(args[field] as? String ?? "") {
                    guard let address = Recipient.address(entry) else { return Self.unreadable(entry) }
                    items.append((Self.key(email: address), address))
                }
            }
            paths = args["attachments"] as? [String] ?? []
        case "messages":
            let to = (args["to"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !to.isEmpty { guard let key = Self.handle(to) else { return Self.unreadable(to) }; items.append((key, to)) }
        case "browse":
            guard ["type", "fill"].contains(action) else { return nil }
            items = ([args["text"]] + (args["fields"] as? [[String: Any]] ?? []).map { $0["text"] }).compactMap { $0 as? String }.flatMap(Self.typed)
        case "computer":
            for step in args["steps"] as? [[String: Any]] ?? [args] {
                let operation = step["operation"] as? String ?? "", text = step["text"] as? String ?? ""
                if ["type", "set"].contains(operation) { items += Self.typed(text) }
                else if Self.pastes(operation, text) { items += Self.typed(pasted) }
            }
        case "automation":
            if action == "script" { items = Self.scripted(args["script"] as? String ?? "", app: args["app"] as? String ?? "") }
            else if action == "openURL" { items = Self.typed(args["url"] as? String ?? "") }
        case "apps":
            if action == "openURL" { items = Self.typed(args["target"] as? String ?? "") }
        case "shell":
            items = Self.shelled(args["command"] as? String ?? "")
        case "shortcuts":
            if action == "run" { items = Self.typed(args["input"] as? String ?? "") }
        default: return nil
        }
        guard !items.isEmpty || !paths.isEmpty else { return nil }
        let (trusted, sent, words) = state.withLock { state in (state.trusted.union(OwnIdentities.keys), answering.flatMap { state.senders[$0] } ?? [], state.words) }
        let reason = "so it may have come from screen, web, mail or file content. Ask the user, or use one they named."
        if let bad = items.first(where: { !trusted.contains($0.key) && !sent.contains($0.key) && !($0.key.hasPrefix("n:") && Self.overlaps(Self.words($0.shown), words, all: true)) }) {
            return "Blocked: \(bad.shown) is not from your request or a contact lookup, \(reason)"
        }
        if let bad = paths.first(where: { Self.holds($0, trusted) == false }) { return "Blocked: the file \(bad) is not from your request or a file lookup, \(reason)" }
        return nil
    }

    private func add(_ text: String) { let found = Self.identifiers(in: text); state.withLock { $0.trusted.formUnion(found) } }

    /// The paths a lookup listed, one per line, with any trailing date dropped.
    private func addFiles(_ text: String) {
        let found = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            var path = Substring(line.components(separatedBy: " [")[0])
            if path.hasSuffix(")"), let open = path.range(of: " (", options: .backwards) { path = path[..<open.lowerBound] }
            return path.hasPrefix("/") ? Self.path(String(path)) : nil
        }
        state.withLock { $0.trusted.formUnion(found) }
    }

    private func holds(_ path: String) -> Bool { let trusted = keys; return Self.holds(path, trusted) }

    private func qualifies(_ text: Any?, emptyAllowed: Bool = false) -> Bool {
        let tokens = Self.words((text as? String) ?? "")
        return tokens.isEmpty ? emptyAllowed : Self.overlaps(tokens, state.withLock { $0.words })
    }

    // MARK: normalizing

    /// `use_tool` carries another tool's name and JSON in its own arguments.
    private static func unwrap(_ name: String, _ arguments: GeneratedContent) -> (String, [String: Any]) {
        func object(_ json: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:] }
        let outer = object(arguments.jsonString)
        guard name == "use_tool", let inner = outer["tool"] as? String else { return (name, outer) }
        return (inner, object(outer["argumentsJSON"] as? String ?? ""))
    }

    private static let stopwords: Set<String> = ["the", "and", "for", "with", "from", "that", "this", "you", "your", "him", "her", "his", "them", "they", "please", "send", "email", "mail", "text", "message", "call", "find", "get", "let", "tell", "ask", "can", "could", "would", "now", "new"]

    /// Words of 3 or more letters that are not filler, so a name matches and "send" does not.
    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }.map(String.init)).subtracting(stopwords)
    }

    /// Whether some (or with `all`, every) word of `wanted` is a word of `known`, or a name of 4 or more letters one letter off it, as a mishearing is. O(|wanted| |known|).
    private static func overlaps(_ wanted: Set<String>, _ known: Set<String>, all: Bool = false) -> Bool {
        func near(_ word: String) -> Bool { known.contains(word) || (word.count >= 4 && known.contains { $0.count >= 4 && withinOne(word, $0) }) }
        return all ? !wanted.isEmpty && wanted.allSatisfy(near) : wanted.contains(where: near)
    }

    private static func withinOne(_ a: String, _ b: String) -> Bool {
        let (a, b) = (Array(a), Array(b))
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0
        while i < min(a.count, b.count), a[i] == b[i] { i += 1 }
        return a.dropFirst(i + (a.count >= b.count ? 1 : 0)) == b.dropFirst(i + (b.count >= a.count ? 1 : 0))
    }

    private static var phone: Regex<Substring> { /\+?\d[\d ().\-]{5,}\d/ }
    private static var domain: Regex<Substring> { /[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,24}/ }
    private static var path: Regex<(Substring, Substring)> { /(?:^|[\s"'(=])(~?\/[^\s"'<>,;|]+)/ }

    /// Every email, number of 7 or more digits, domain and path in `text`, as the keys the checks look up. O(length).
    static func identifiers(in text: String) -> Set<String> {
        var found = Set<String>()
        for match in text.matches(of: Recipient.email) { found.insert(key(email: String(match.output))) }
        for match in text.matches(of: phone) { if let key = key(phone: match.output) { found.insert(key) } }
        for match in text.matches(of: domain) { found.insert(key(host: String(match.output))) }
        for match in text.matches(of: path) { found.insert(path(String(match.output.1).trimmingCharacters(in: CharacterSet(charactersIn: ".)")))) }
        return found
    }

    private static func key(email: String) -> String { "e:" + Recipient.fold(email) }
    /// The last ten digits, so +1 (415) 555-0100 and 4155550100 are one number.
    private static func key(phone: Substring) -> String? { let digits = phone.filter(\.isNumber); return digits.count >= 7 ? "p:" + digits.suffix(10) : nil }
    /// The registrable domain; a two-letter top level under a short second label (co.uk) keeps one more label.
    private static func key(host: String) -> String {
        let labels = Recipient.fold(host).split(separator: ".")
        guard labels.count > 2 else { return "d:" + labels.joined(separator: ".") }
        return "d:" + labels.suffix(labels[labels.count - 1].count == 2 && labels[labels.count - 2].count <= 3 ? 3 : 2).joined(separator: ".")
    }
    private static func path(_ raw: String) -> String { "f:" + ((raw as NSString).expandingTildeInPath as NSString).standardizingPath }

    /// A recipient field's value as a key: an email, or a phone number.
    private static func handle(_ text: String) -> String? {
        if let address = Recipient.address(text) { return key(email: address) }
        return Recipient.phone(text).flatMap { key(phone: Substring($0)) }
    }

    private static func unreadable(_ entry: String) -> String {
        "Blocked: \(entry) is not one plain email address or phone number, so it cannot be checked and may hide another recipient. Use name@domain.com or a number."
    }

    /// The address a mail row's sender field names: inside its last angle brackets when it has them, so a display name cannot add another.
    private static func sender(in field: String) -> Set<String> {
        let text = field.trimmingCharacters(in: .whitespaces)
        guard text.hasSuffix(">"), let open = text.lastIndex(of: "<") else { return identifiers(in: text) }
        return identifiers(in: String(text[text.index(after: open)..<text.index(before: text.endIndex)]))
    }

    /// A chord or menu item that pastes the clipboard.
    private static func pastes(_ operation: String, _ text: String) -> Bool {
        let lower = text.lowercased()
        return operation == "key" ? (lower.contains("cmd") || lower.contains("command") || lower.contains("⌘")) && lower.hasSuffix("v") : operation == "menu" && lower.contains("paste")
    }

    /// Every address, `+` number, mail or message link and data-carrying web link in text that goes to a field, a link or a shortcut. Other text is content, not a destination.
    /// A link with no query or credentials only navigates, so Sentinel's domain rules cover it and it is not held to the goal.
    private static func typed(_ text: String) -> [Item] {
        var found: [Item] = text.matches(of: Recipient.email).map { (key(email: String($0.output)), String($0.output)) }
        for match in text.matches(of: /\+\d[\d ().\-]{5,}\d/) { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
        for match in text.matches(of: /(?:mailto|sms|imessage|tel|facetime-audio|facetime):([^\s"'<>?]*)/.ignoresCase()) {
            for entry in Recipient.entries(match.output.1.removingPercentEncoding ?? String(match.output.1)) {
                if let handle = handle(entry) { found.append((handle, entry)) } else { found.append(("x:" + entry, entry)) }
            }
        }
        for match in text.matches(of: /https?:\/\/[^\s"'<>]+/.ignoresCase()) {
            guard let link = URLComponents(string: String(match.output)), let host = link.host, link.query != nil || link.user != nil || link.password != nil else { continue }
            found.append((key(host: host), host))
        }
        return found
    }

    /// What a script for Mail or Messages that sends or names a recipient addresses: its emails, numbers and named buddies.
    private static func scripted(_ script: String, app: String) -> [Item] {
        let lower = script.lowercased()
        guard ["com.apple.mail", "com.apple.mobilesms", "com.apple.ichat"].contains(app.lowercased()), ["send", "outgoing message", "recipient", "buddy", "participant"].contains(where: lower.contains) else { return [] }
        var found = typed(script)
        for match in script.matches(of: phone) { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
        for match in script.matches(of: /(?:buddy|participant|recipient)\s+(?:named\s+|whose name is\s+)?"([^"]+)"/.ignoresCase()) {
            let literal = String(match.output.1)
            found.append((handle(literal) ?? "n:" + literal, literal))
        }
        return found
    }

    /// The destinations of a shell command that mails, scripts, opens a link, runs a shortcut, or sends with `curl` or `wget`. Other commands are left alone, so an address in a `git` argument is not a recipient.
    private static func shelled(_ command: String) -> [Item] {
        let lower = command.lowercased()
        guard lower.firstMatch(of: /\b(?:osascript|sendmail|mailx?|msmtp|mutt|swaks|ssmtp|curl|wget|open|shortcuts)\b/) != nil else { return [] }
        var found = typed(command)
        if lower.firstMatch(of: /\b(?:osascript|sendmail|mailx?|msmtp|mutt|swaks|ssmtp)\b/) != nil {
            for match in command.matches(of: phone) { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
        }
        if lower.firstMatch(of: /\b(?:curl|wget)\b/) != nil, command.firstMatch(of: /\s(?:-d|-F|-T|--data[\w-]*|--form[\w-]*|--upload-file|--json|--post-[\w-]+)/) != nil {
            for match in command.matches(of: /https?:\/\/([^\s"'<>\/:?#]+)/.ignoresCase()) { found.append((key(host: String(match.output.1)), String(match.output.1))) }
        }
        return found
    }

    /// A path counts when it, or a folder above it, was named or listed by a lookup. O(depth).
    private static func holds(_ raw: String, _ trusted: Set<String>) -> Bool {
        var current = ((raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath as NSString).standardizingPath as NSString
        while current.length > 1 {
            if trusted.contains("f:" + (current as String)) { return true }
            current = current.deletingLastPathComponent as NSString
        }
        return false
    }
}

/// The person's own addresses and numbers, from their Contacts card. They are trusted in every turn, since a note or mail to oneself is the ordinary case.
/// Set once by the app; only emails and phone numbers count, so a shared mail domain is not trusted with them.
public enum OwnIdentities {
    private static let stored = OSAllocatedUnfairLock(initialState: Set<String>())
    static var keys: Set<String> { stored.withLock { $0 } }

    public static func trust(_ handles: [String]) {
        let found = handles.flatMap { TrustLedger.identifiers(in: $0) }.filter { $0.hasPrefix("e:") || $0.hasPrefix("p:") }
        stored.withLock { $0 = Set(found) }
    }
}

/// How a recalled memory says its addresses came from the person. A fact is saved with the words the person wrote, so a fact whose identifiers are all in those words is theirs,
/// and one the model inferred from a page or a mail is not.
public enum MemoryTrust {
    static let marker = " (in the user's own words)"

    /// The line a memory search shows: `id: text`, marked when the text has identifiers and all of them are in `source`. The marker is stripped from the text, so a fact cannot claim it. O(length).
    public static func line(id: String, text: String, source: String) -> String {
        let text = text.replacingOccurrences(of: marker, with: "")
        let found = TrustLedger.identifiers(in: text)
        return "\(id): \(text)" + (!found.isEmpty && found.isSubset(of: TrustLedger.identifiers(in: source)) ? marker : "")
    }
}
