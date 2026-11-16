import Foundation
import FoundationModels
import os

/// The silent floor under every outbound action. A recipient, number, address typed into a field, or attachment must come from what the person asked for
/// (their words, a routine's or task's text), a Contacts or file lookup for a name in those words, or the sender of the message being answered.
/// Anything else, including an address that only appeared on screen, on a web page, in mail or in a file, is refused with a reason the model reads and reports.
/// It never asks. Allowing what is known is stricter than refusing what is untrusted, so one set of trusted identifiers is enough: nothing untrusted is recorded.
/// Covered: mail send, reply and forward (to, cc, bcc, attachments), messages send, and an address or `+` number typed with browse or computer, which is best effort
/// because the host cannot see which field a typed line lands in. Drafts and links in a message body are not checked. Each check is O(arguments) hash lookups.
final class TrustLedger: Sendable {
    private struct State {
        var trusted: Set<String> = [], words: Set<String> = [], fileText = ""
        var senders: [String: Set<String>] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Words the person wrote. O(length).
    func learn(goal text: String) {
        let found = Self.identifiers(in: text), words = Self.words(text)
        state.withLock { $0.trusted.formUnion(found); $0.words.formUnion(words) }
    }

    /// What a finished call adds. A lookup counts only for a name the goal used, so a page cannot steer Rick to another contact or file. O(result).
    func observe(_ name: String, _ arguments: GeneratedContent, result: String) {
        let (tool, args) = Self.unwrap(name, arguments)
        switch tool {
        case "contacts":
            if qualifies(args["query"]) { add(result) }
        case "resolve":
            let refs = args["refs"] as? [[String: Any]] ?? []
            for line in result.split(separator: "\n") {
                guard let number = Int(line.prefix { $0.isNumber }), refs.indices.contains(number - 1), let kind = refs[number - 1]["kind"] as? String, kind == "person" || kind == "file", qualifies(refs[number - 1]["text"], emptyAllowed: kind == "file"),
                      let arrow = line.range(of: " -> ") else { continue }
                let payload = String(line[arrow.upperBound...])
                if kind == "file" { addFiles(payload) } else { add(payload) }
            }
        case "memory", "memory_edit":
            if ["search", "list"].contains(args["action"] as? String ?? "") { add(result) }
        case "files":
            switch args["action"] as? String {
            case "search": if qualifies(args["query"]) { addFiles(result) }
            case "write", "move": for key in ["path", "dest"] { if let path = args[key] as? String { state.withLock { $0.trusted.insert(Self.path(path)) } } }
            default: break
            }
        case "mail":
            // The sender is the first field of a read's header line and the second of an inbox row; a subject can carry anyone's address.
            if args["action"] as? String == "read", let id = args["id"] as? String, let header = result.split(separator: "\n").dropFirst().first {
                let sender = Self.identifiers(in: String(header.components(separatedBy: " | ")[0]))
                state.withLock { $0.senders[id] = sender }
            } else if args["action"] as? String == "inbox" {
                for row in result.split(separator: "\n") {
                    let fields = row.components(separatedBy: " | ")
                    guard fields.count >= 4, fields[3].hasPrefix("id ") else { continue }
                    let sender = Self.identifiers(in: fields[1])
                    state.withLock { $0.senders[String(fields[3].dropFirst(3)), default: []].formUnion(sender) }
                }
            }
        default: break
        }
    }

    /// The reason a call must not run, or nil. Only the outbound calls are looked at.
    func violation(_ name: String, _ arguments: GeneratedContent) -> String? {
        let (tool, args) = Self.unwrap(name, arguments)
        var items: [(key: String, shown: String)] = [], paths: [String] = []
        let answering = args["action"] as? String == "reply" ? args["id"] as? String : nil
        switch tool {
        case "mail":
            guard let action = args["action"] as? String, ["send", "reply", "forward"].contains(action) else { return nil }
            for field in ["to", "cc", "bcc"] {
                for entry in (args[field] as? String ?? "").split(whereSeparator: { ",; \n".contains($0) }) { if let key = Self.handle(String(entry)) { items.append((key, String(entry))) } }
            }
            paths = args["attachments"] as? [String] ?? []
        case "messages":
            if let to = (args["to"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), let key = Self.handle(to) { items.append((key, to)) }
        case "browse":
            guard ["type", "fill"].contains(args["action"] as? String ?? "") else { return nil }
            items = (([args["text"]] + (args["fields"] as? [[String: Any]] ?? []).map { $0["text"] }).compactMap { $0 as? String }).compactMap(Self.typed)
        case "computer":
            let steps = args["steps"] as? [[String: Any]] ?? [args]
            items = steps.filter { ["type", "set"].contains($0["operation"] as? String ?? "") }.compactMap { ($0["text"] as? String).flatMap(Self.typed) }
        default: return nil
        }
        guard !items.isEmpty || !paths.isEmpty else { return nil }
        let (trusted, sent, fileText) = state.withLock { state in (state.trusted, answering.flatMap { state.senders[$0] } ?? [], state.fileText) }
        let reason = "so it may have come from screen, web, mail or file content. Ask the user, or use one they named."
        if let bad = items.first(where: { !trusted.contains($0.key) && !sent.contains($0.key) }) { return "Blocked: \(bad.shown) is not from your request or a contact lookup, \(reason)" }
        if let bad = paths.first(where: { !Self.holds($0, trusted, fileText) }) { return "Blocked: the file \(bad) is not from your request or a file lookup, \(reason)" }
        return nil
    }

    private func add(_ text: String) { let found = Self.identifiers(in: text); state.withLock { $0.trusted.formUnion(found) } }

    private func addFiles(_ text: String) { state.withLock { $0.fileText += text + "\n" } }

    private func qualifies(_ text: Any?, emptyAllowed: Bool = false) -> Bool {
        let tokens = Self.words((text as? String) ?? "")
        return tokens.isEmpty ? emptyAllowed : state.withLock { !$0.words.isDisjoint(with: tokens) }
    }

    // MARK: normalizing

    /// `use_tool` carries another tool's name and JSON in its own arguments.
    private static func unwrap(_ name: String, _ arguments: GeneratedContent) -> (String, [String: Any]) {
        func object(_ json: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:] }
        let outer = object(arguments.jsonString)
        guard name == "use_tool", let inner = outer["tool"] as? String else { return (name, outer) }
        return (inner, object(outer["argumentsJSON"] as? String ?? ""))
    }

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 2 }.map(String.init))
    }

    private static var email: Regex<Substring> { /[A-Za-z0-9._%+\-']+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}/ }
    private static var phone: Regex<Substring> { /\+?\d[\d ().\-]{5,}\d/ }
    private static var domain: Regex<Substring> { /[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,24}/ }
    private static var path: Regex<(Substring, Substring)> { /(?:^|[\s"'(=])(~?\/[^\s"'<>,;|]+)/ }

    /// Every email, number of 7 or more digits, domain and path in `text`, as the keys the checks look up. O(length).
    static func identifiers(in text: String) -> Set<String> {
        var found = Set<String>()
        for match in text.matches(of: email) { found.insert(key(email: match.output)) }
        for match in text.matches(of: phone) { if let key = key(phone: match.output) { found.insert(key) } }
        for match in text.matches(of: domain) { found.insert(key(host: String(match.output))) }
        for match in text.matches(of: path) { found.insert(path(String(match.output.1).trimmingCharacters(in: CharacterSet(charactersIn: ".)")))) }
        return found
    }

    private static func key(email: Substring) -> String { "e:" + email.lowercased() }
    /// The last ten digits, so +1 (415) 555-0100 and 4155550100 are one number.
    private static func key(phone: Substring) -> String? { let digits = phone.filter(\.isNumber); return digits.count >= 7 ? "p:" + digits.suffix(10) : nil }
    /// The registrable domain; a two-letter top level under a short second label (co.uk) keeps one more label.
    private static func key(host: String) -> String {
        let labels = host.lowercased().split(separator: ".")
        guard labels.count > 2 else { return "d:" + labels.joined(separator: ".") }
        return "d:" + labels.suffix(labels[labels.count - 1].count == 2 && labels[labels.count - 2].count <= 3 ? 3 : 2).joined(separator: ".")
    }
    private static func path(_ raw: String) -> String { "f:" + ((raw as NSString).expandingTildeInPath as NSString).standardizingPath }

    /// A recipient field's value as a key: an email, or a phone number.
    private static func handle(_ text: String) -> String? {
        if text.wholeMatch(of: email) != nil { return key(email: Substring(text)) }
        return text.allSatisfy { $0.isNumber || " +-().".contains($0) } ? key(phone: Substring(text)) : nil
    }

    /// Text typed into a field that is itself an address, a `+` number or a full link. Other text is content, not a destination.
    private static func typed(_ raw: String) -> (key: String, shown: String)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.wholeMatch(of: email) != nil { return (key(email: Substring(text)), text) }
        if text.hasPrefix("+"), text.wholeMatch(of: phone) != nil, let key = key(phone: Substring(text)) { return (key, text) }
        if text.lowercased().hasPrefix("http"), let host = URLComponents(string: text)?.host { return (key(host: host), host) }
        return nil
    }

    /// A path counts when it, or a folder above it, was named, or a lookup listed it. O(depth).
    private static func holds(_ raw: String, _ trusted: Set<String>, _ fileText: String) -> Bool {
        var current = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath as NSString
        current = current.standardizingPath as NSString
        if fileText.contains(current as String) { return true }
        while current.length > 1 {
            if trusted.contains("f:" + (current as String)) { return true }
            current = current.deletingLastPathComponent as NSString
        }
        return false
    }
}
