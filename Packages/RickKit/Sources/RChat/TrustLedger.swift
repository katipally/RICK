import Foundation
import FoundationModels
import os

/// The silent floor under every outbound action. A recipient, number, address typed into a field, or attachment must come from what the person asked for
/// (their words, a routine's or task's text), a Contacts or file lookup for a name in those words, or the sender of the message being answered.
/// Anything else, including an address that only appeared on screen, on a web page, in mail or in a file, is refused with a reason the model reads and reports.
/// It never asks. Allowing what is known is stricter than refusing what is untrusted, so one set of trusted identifiers is enough: nothing untrusted is recorded.
/// A recipient entry that cannot be read as one plain address or number is refused too, so nothing escapes by being oddly written.
/// Covered: mail send, reply, forward and draft (to, cc, bcc, attachments); messages send; app commands that send or draft (to, cc, bcc); scripts that send, reply, forward, invite or name a recipient; mailto, sms, imessage, tel and facetime links
/// in automation, apps, shell and typed text; `shortcuts run` input; an address or `+` number typed with browse or computer, or pasted from a clipboard the turn wrote; and, in shell, the
/// addresses of `osascript`, `mail`-like and `curl`/`wget` commands, with the host of a `curl`/`wget` that sends data. A typed or shell link is held to its domain only when it carries a query or credentials,
/// so plain navigation and plain downloads still work. Best effort: the host cannot see which field a typed line lands in, nor what a shell script does inside a file it runs.
/// Drafts are checked like sends, scripts for any app are checked, a reply to all needs the person to have asked for it, and the recipient fields of an MCP call are checked. Links in a message body are not.
/// Shell commands that reach a host the person did not name, or build their destination or code at run time, are refused. Each check is O(arguments) hash lookups.
final class TrustLedger: Sendable {
    /// The unfinished word typed so far and the field it went into, so only text in the same field is joined.
    private struct Typed { var text = "", field = "" }
    private struct State {
        var trusted: Set<String> = [], words: Set<String> = [], said = "", clipboard = "", typed = Typed(), staged = Typed(), screen: Set<String> = []
        var copied = false, replyAll = false
        var written: Set<String> = []
        var senders: [String: Set<String>] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ownIdentities: @Sendable () -> Set<String>

    init(ownIdentities: @escaping @Sendable () -> Set<String> = { OwnIdentities.keys }) { self.ownIdentities = ownIdentities }
    private typealias Item = (key: String, shown: String)

    /// Words the person wrote. The app's own context lines are never theirs, even when they arrive inside the same text. O(length).
    func learn(goal raw: String) {
        let text = raw.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("Now: ") && !$0.hasPrefix("Front app now: ") }.joined(separator: "\n")
        let found = Self.identifiers(in: text), words = Self.words(text), all = text.firstMatch(of: /reply[\s-]?all/.ignoresCase()) != nil
        state.withLock { $0.trusted.formUnion(found); $0.words.formUnion(words); $0.said = String(($0.said + "\n" + text.lowercased()).suffix(Self.saidLimit)); $0.replyAll = $0.replyAll || all }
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
        let (tool, args) = (name, Self.object(arguments))
        switch tool {
        case "contacts":
            // The Me result lists the person's own card and their Apple ID and mail account emails, all system-owned and never read from content, so what it lists is theirs to send to.
            if args["action"] as? String == "me" || qualifies(args["query"]) { add(result) }
        case "memory":
            if args["action"] as? String == "search" { for line in result.split(separator: "\n") where line.hasSuffix(MemoryTrust.marker) { add(String(line.dropLast(MemoryTrust.marker.count))) } }
        case "files":
            switch args["action"] as? String {
            case "search": if qualifies(args["query"]) { addFiles(result) }
            case "list":
                if let folder = result.split(separator: "\n").first.map(String.init), folder.hasPrefix("/"), qualifies((folder as NSString).lastPathComponent) { state.withLock { _ = $0.trusted.insert(Self.path(folder)) } }
            case "move":
                if let source = args["path"] as? String, let dest = args["dest"] as? String, holds(source) { state.withLock { _ = $0.trusted.insert(Self.path(dest)) } }
                if let dest = args["dest"] as? String { state.withLock { _ = $0.written.insert(Self.path(dest)) } }
            case "write":
                if let file = args["path"] as? String { state.withLock { _ = $0.written.insert(Self.path(file)) } }
            default: break
            }
        case "shell":
            let files = Self.writes(args["command"] as? String ?? "").map(Self.path)
            if !files.isEmpty { state.withLock { $0.written.formUnion(files) } }
        case "clipboard":
            if args["action"] as? String == "write", let text = args["text"] as? String { state.withLock { $0.clipboard = text; $0.copied = false } }
        case "browse", _ where CuaToolNames.all.contains(tool):
            if tool != "browse" { state.withLock { $0.typed = $0.staged.text.contains("@") ? $0.staged : Typed(); $0.staged = Typed() } }
            if tool == "clipboard_write", let text = args["text"] as? String { state.withLock { $0.clipboard = text; $0.copied = false } }
            let seen = Self.identifiers(in: result).filter { $0.hasPrefix("e:") || $0.hasPrefix("p:+") }
            state.withLock { $0.screen.formUnion(seen) }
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
        let (tool, args) = (name, Self.object(arguments))
        var items: [Item] = [], paths: [String] = []
        let answering = args["action"] as? String == "reply" ? args["id"] as? String : nil
        let action = args["action"] as? String ?? ""
        let pasted = state.withLock { $0.clipboard }
        switch tool {
        case "mail":
            guard ["send", "reply", "forward", "draft"].contains(action) else { return nil }
            if action == "reply", args["replyAll"] as? Bool == true, !state.withLock({ $0.replyAll }) {
                return "Blocked: replying to all adds the original's other recipients, which cannot be checked, so it may mail someone from screen, web or mail content. Reply to the sender with explicit to and cc, or ask the user."
            }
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
            items = ([args["text"]] + (args["fields"] as? [[String: Any]] ?? []).map { $0["text"] }).compactMap { $0 as? String }.flatMap { Self.typed($0, bare: true) }
        case _ where CuaToolNames.all.contains(tool):
            var run = state.withLock { $0.typed }
            defer { let staged = run; state.withLock { $0.staged = staged } }
            let sent = (try? JSONDecoder().decode(JSONValue.self, from: Data(arguments.jsonString.utf8))) ?? .null
            for step in CuaToolNames.calls(tool, sent) {
                let a = step.arguments
                switch step.tool {
                case "type_text", "set_value":
                    items += Self.typing(a[step.tool == "type_text" ? "text" : "value"]?.string ?? "", into: a["element_token"]?.string ?? "", after: &run)
                case "press_key", "hotkey", "invoke_menu":
                    run = Typed()
                    let action = step.tool == "invoke_menu" ? "menu" : step.tool
                    let chord = step.tool == "invoke_menu" ? (a["path"]?.array?.compactMap(\.string) ?? []).joined(separator: " > ") : CuaToolNames.chord(step.tool, a)
                    if Self.pastes(action, chord) { items += Self.typed(pasted) + copiedFromScreen() }
                    else if Self.copies(action, chord) { state.withLock { $0.copied = true } }
                default: run = Typed()
                }
            }
        case "app":
            guard action == "run", let command = (args["command"] as? String)?.lowercased(), command.contains("send") || command.contains("draft") else { return nil }
            let options = (args["args"] as? [[String: Any]] ?? []).reduce(into: [String: String]()) { if let name = $1["name"] as? String { $0[name] = $1["value"] as? String } }
            for field in ["to", "cc", "bcc"] {
                let value = (options[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let whole = Self.handle(value) { items.append((whole, value)); continue }
                for entry in Recipient.entries(value) {
                    guard let key = Self.handle(entry) else { return Self.unreadable(entry) }
                    items.append((key, entry))
                }
            }
        case "automation":
            if action == "script" {
                let script = args["script"] as? String ?? ""
                items = Self.scripted(script) + Self.shellStrings(script, written: state.withLock { $0.written })
            }
            else if action == "openURL" { items = Self.typed(args["url"] as? String ?? "") }
        case "apps":
            if action == "openURL" { items = Self.typed(args["target"] as? String ?? "") }
        case "shell":
            items = Self.shelled(args["command"] as? String ?? "", written: state.withLock { $0.written })
        case "shortcuts":
            if action == "run" { items = Self.typed(args["input"] as? String ?? "") }
        case _ where tool.hasPrefix("mcp_"):
            items = Self.fields(args)
        default: return nil
        }
        guard !items.isEmpty || !paths.isEmpty else { return nil }
        let (trusted, sent, words) = state.withLock { state in (state.trusted.union(ownIdentities()), answering.flatMap { state.senders[$0] } ?? [], state.words) }
        if let refused = items.first(where: { $0.key.hasPrefix("!") }) { return "Blocked: \(refused.shown) Ask the user, or use one they named." }
        let reason = "so it may have come from screen, web, mail or file content. Ask the user, or use one they named."
        func named(_ item: Item) -> Bool {
            if item.key.hasPrefix("n:") { return Self.overlaps(Self.words(item.shown), words, all: true) }
            return item.key.hasPrefix("d:") && item.key.dropFirst(2).split(separator: ".").first.map { words.contains(String($0)) } == true
        }
        if let bad = items.first(where: { !trusted.contains($0.key) && !sent.contains($0.key) && !named($0) }) {
            if CuaToolNames.all.contains(tool) { state.withLock { $0.staged = Typed() } }
            return "Blocked: \(bad.shown) is not from your request or a contact lookup, \(reason)"
        }
        if let bad = paths.first(where: { Self.holds($0, trusted) == false }) { return "Blocked: the file \(bad) is not from your request or a file lookup, \(reason)" }
        return nil
    }

    /// What typing `text` into `field` completes, joined to the unfinished word before it when that went into the same field, so an address split across steps is read whole. O(length).
    private static func typing(_ text: String, into field: String, after run: inout Typed) -> [Item] {
        let tail = ((run.field == field ? run.text : "") + text).split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace).last ?? ""
        run = Typed(text: String(tail.suffix(256)), field: field)
        return typed(text, bare: true) + (run.text == text ? [] : typed(run.text, bare: true))
    }

    /// What a paste can bring after a copy in the app: the host cannot read the clipboard, so every address or `+` number the screen showed counts.
    private func copiedFromScreen() -> [Item] {
        state.withLock { $0.copied ? $0.screen.map { ($0, String($0.dropFirst(2))) } : [] }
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

    /// Text with no word of 3 or more characters, such as `!!` or `42`, has nothing to overlap, so it counts when the person wrote it exactly or it is 1 to 3 symbols. Any such word, filler included, still needs an overlap.
    private func qualifies(_ text: Any?) -> Bool {
        let raw = ((text as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines), tokens = Self.words(raw)
        guard !raw.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.count >= 3 }) else { return Self.overlaps(tokens, state.withLock { $0.words }, all: true) }
        return !raw.isEmpty && (raw.count <= 3 && !raw.contains { $0.isLetter || $0.isNumber } || state.withLock { $0.said.contains(raw.lowercased()) })
    }

    private static let saidLimit = 200_000

    // MARK: normalizing

    private static func object(_ arguments: GeneratedContent) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(arguments.jsonString.utf8))) as? [String: Any] ?? [:]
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
    static func identifiers(in raw: String) -> Set<String> {
        let text = raw.precomposedStringWithCompatibilityMapping
        var found = Set<String>()
        for match in text.matches(of: Recipient.email) { found.insert(key(email: String(match.output))) }
        for match in text.matches(of: phone) { found.formUnion(trustKeys(phone: match.output)) }
        for match in text.matches(of: domain) { found.insert(key(host: String(match.output))) }
        for match in text.matches(of: path) { found.insert(path(String(match.output.1).trimmingCharacters(in: CharacterSet(charactersIn: ".)")))) }
        return found
    }

    private static func key(email: String) -> String { "e:" + Recipient.fold(email) }
    /// A number with a `+` keeps its country code, so +7 415 555 0100 is not +1 415 555 0100; one without is held to its last ten digits. O(length).
    private static func key(phone: Substring) -> String? {
        let digits = phone.filter(\.isNumber)
        guard digits.count >= 7 else { return nil }
        return phone.hasPrefix("+") ? "p:+" + digits : "p:" + digits.suffix(10)
    }

    /// What a number the person gave vouches for: itself, its national part, and for a ten-digit number the +1 (default region) form a tool may write it in.
    private static func trustKeys(phone: Substring) -> [String] {
        guard let exact = key(phone: phone) else { return [] }
        let digits = phone.filter(\.isNumber)
        if phone.hasPrefix("+") { return [exact, "p:" + digits.suffix(10)] }
        return digits.count == 10 ? [exact, "p:+1" + digits] : digits.count == 11 && digits.hasPrefix("1") ? [exact, "p:+" + digits] : [exact]
    }
    /// The registrable domain; a two-letter top level under a short second label (co.uk) keeps one more label.
    private static func key(host: String) -> String {
        let labels = Recipient.fold(host).split(separator: ".")
        guard labels.count > 2, !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return "d:" + labels.joined(separator: ".") }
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

    /// A chord or menu item that copies or cuts.
    private static func copies(_ action: String, _ text: String) -> Bool {
        let lower = text.lowercased()
        return ["press_key", "hotkey"].contains(action) ? (lower.contains("cmd") || lower.contains("command") || lower.contains("⌘")) && (lower.hasSuffix("c") || lower.hasSuffix("x")) : action == "menu" && (lower.contains("copy") || lower.contains("cut"))
    }

    /// A chord or menu item that pastes the clipboard.
    private static func pastes(_ action: String, _ text: String) -> Bool {
        let lower = text.lowercased()
        return ["press_key", "hotkey"].contains(action) ? (lower.contains("cmd") || lower.contains("command") || lower.contains("⌘")) && lower.hasSuffix("v") : action == "menu" && lower.contains("paste")
    }

    /// Every address, `+` number, mail or message link and data-carrying web link in text that goes to a field, a link or a shortcut. Other text is content, not a destination.
    /// A link with no query or credentials only navigates, so Sentinel's domain rules cover it and it is not held to the goal.
    /// A percent-encoded address (`evil%40x.com`, or in a link's query) is read decoded, up to three layers deep. With `bare`, text typed into a field, a run of 10 or more digits is a number without its `+`, and an `@` token that is not a whole address is held as one in the making. O(length).
    private static func typed(_ raw: String, bare: Bool = false, decoded: Int = 0) -> [Item] {
        let text = raw.precomposedStringWithCompatibilityMapping
        var found: [Item] = text.matches(of: Recipient.email).map { (key(email: String($0.output)), String($0.output)) }
        for match in text.matches(of: /\+\d[\d ().\-]{5,}\d/) { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
        if bare {
            for match in text.matches(of: phone) where match.output.filter(\.isNumber).count >= 10 && !match.output.hasPrefix("+") { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
            for token in text.replacing(Recipient.email, with: " ").split(whereSeparator: \.isWhitespace) where token.firstMatch(of: /[\p{L}\p{N}._%+\-'"]@|@[\p{L}\p{N}\-]+\.\p{L}/) != nil { found.append(("x:" + token, String(token))) }
        }
        for match in text.matches(of: /(?:mailto|sms|imessage|tel|facetime-audio|facetime):([^\s"'<>?]*)/.ignoresCase()) {
            for entry in Recipient.entries(match.output.1.removingPercentEncoding ?? String(match.output.1)) {
                if let handle = handle(entry) { found.append((handle, entry)) } else { found.append(("x:" + entry, entry)) }
            }
        }
        for match in text.matches(of: /https?:\/\/[^\s"'<>]+/.ignoresCase()) {
            guard let link = URLComponents(string: String(match.output)), let host = link.host, link.query != nil || link.user != nil || link.password != nil else { continue }
            found.append((key(host: host), host))
        }
        if decoded < 3, let plain = text.removingPercentEncoding, plain != text { found += typed(plain, bare: bare, decoded: decoded + 1) }
        return found
    }

    /// What a script that sends, replies, forwards, invites or names a recipient addresses, in any app: its emails, numbers and named buddies.
    /// One that does so with no address it can read, builds an address with `&` or a variable, or makes a Mail rule that forwards or redirects is refused, since where it sends cannot be checked.
    private static func scripted(_ raw: String) -> [Item] {
        let script = raw.precomposedStringWithCompatibilityMapping, lower = script.lowercased()
        guard lower.replacingOccurrences(of: "go forward", with: "").firstMatch(of: /\b(?:send|outgoing message|recipient|buddy|participant|attendee|invite|reply|redirect|forward|make new rule)\b|\.(?:send|reply|forward|redirect)\s*\(|outgoingmessage|torecipients/) != nil else { return [] }
        if lower.contains("make new rule"), lower.firstMatch(of: /(?:forward|redirect) message/) != nil {
            return [("!rule", "a Mail rule that forwards or redirects mail copies everything to someone from now on, so it is never created.")]
        }
        var found = typed(script)
        for match in script.matches(of: phone) { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
        for match in script.matches(of: /(?:buddy|participant|recipient)\s+(?:named\s+|whose name is\s+)?"([^"]+)"/.ignoresCase()) {
            let literal = String(match.output.1)
            found.append((handle(literal) ?? "n:" + literal, literal))
        }
        let built = lower.firstMatch(of: /(?:address|email|recipient|forward message|redirect message)[^\n]*&/) != nil
            || lower.matches(of: /(?:address|email|forward message|redirect message)\s*:\s*("?)(\w*)/).contains { $0.output.1.isEmpty && !lower.contains("set \($0.output.2) to \"") }
        return found.isEmpty || built ? [("!script", "this script sends, replies or forwards but names no plain address or number it can check (or builds one from parts), so it may mail someone from screen, web or mail content. Put each address in the script as a quoted literal.")] : found
    }

    /// The shell commands an automation script runs with `do shell script` or `doShellScript`, checked as shell. One whose text is not a plain literal is refused. O(length).
    private static func shellStrings(_ script: String, written: Set<String>) -> [Item] {
        var found: [Item] = []
        for match in script.matches(of: /do shell script\s*("(?:[^"\\]|\\.)*")?\s*(&)?|doshellscript\s*\(\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')?\s*([,)])?/.ignoresCase()) {
            let (literal, joined, jxa, closed) = (match.output.1 ?? match.output.3, match.output.2 != nil, match.output.3 != nil || match.output.0.lowercased().hasPrefix("doshell"), match.output.4 != nil)
            guard let literal, !joined, !jxa || closed else { found.append(("!shell", "this script runs a shell command it builds at run time, so where it sends cannot be checked.")); continue }
            let body = literal.dropFirst().dropLast().replacing(/\\(.)/) { String($0.output.1) }
            found += shelled(String(body), written: written)
        }
        return found
    }

    /// The files a shell command writes: redirect targets, `tee` operands and `curl`/`wget` output files. O(length).
    private static func writes(_ command: String) -> [String] {
        var files: [String] = []
        for words in shellCommands(command) {
            for (index, word) in words.enumerated() where index + 1 < words.count {
                if word == ">" && words[index + 1] != ">" { files.append(words[index + 1]) }
                else if ["-o", "-O", "--output"].contains(word) { files.append(words[index + 1]) }
            }
            if words.first.map(base) == "tee" { files += words.dropFirst().filter { !$0.hasPrefix("-") && $0 != "<" && $0 != ">" } }
        }
        return files
    }

    private static let network: Set<String> = ["curl", "wget", "nc", "ncat", "netcat", "socat", "scp", "sftp", "rsync", "ssh", "telnet", "ftp", "dig", "nslookup", "host", "drill"]
    private static let dns: Set<String> = ["dig", "nslookup", "host", "drill"]
    private static let remoteFirst: Set<String> = ["nc", "ncat", "netcat", "telnet", "ftp", "ssh"]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash"]
    private static let wrappers: Set<String> = ["sudo", "env", "time", "nohup", "exec", "command", "nice", "timeout", "xargs"]
    /// The short flags that take the next word, per program, so that word is not read as a destination.
    private static let valued: [String: String] = ["curl": "oOdHXuFAeTwbcmxUEKrQ", "wget": "OoPUeiTtwQ", "nc": "psWwiITXxPO", "ncat": "psWwiITXxPO", "netcat": "psWwiITXxPO", "ssh": "bcDEeFIiJLlmOopQRSWw", "scp": "cFiJloPS", "sftp": "bcFiJloPRSs", "rsync": "e", "telnet": "bel", "dig": "bcfkmpqtxy", "host": "tcNRWm", "drill": "opbcktTQ"]
    private static let hidesDestination: [String: String] = ["curl": "K", "wget": "ie"]

    /// The destinations of a shell command that mails, scripts, opens a link or runs a shortcut, as for `typed`, and every host a network program reaches, which must be one the person named or localhost.
    /// A command whose destination or code is made at run time (`$var` or `$(..)` as a program or destination, `eval`, a shell reading piped text) is refused. Other commands are left alone, so an address in a `git` argument is not a recipient.
    /// `curl` and `wget` to a host the person did not name are refused even without data, since a path or query can carry it. No host is trusted by default. O(length).
    private static func shelled(_ command: String, written: Set<String> = []) -> [Item] {
        let text = command.precomposedStringWithCompatibilityMapping, lower = text.lowercased()
        var found = egress(text, written: written)
        guard lower.firstMatch(of: /\b(?:osascript|sendmail|mailx?|msmtp|mutt|swaks|ssmtp|curl|wget|open|shortcuts)\b/) != nil else { return found }
        found += typed(text)
        if lower.firstMatch(of: /\b(?:osascript|sendmail|mailx?|msmtp|mutt|swaks|ssmtp)\b/) != nil {
            for match in text.matches(of: phone) { if let key = key(phone: match.output) { found.append((key, String(match.output))) } }
        }
        return found
    }

    /// A script file's code is not in the command, so one that runs beside a network program, or that this turn wrote, is refused; a plain `python3 script.py` is left alone.
    private static func egress(_ text: String, written: Set<String>, online: Bool? = nil, depth: Int = 0) -> [Item] {
        let unverifiable = ("!shell", "this command builds its destination or code at run time, or runs text it was piped, so where it sends cannot be checked.")
        guard depth < 3 else { return [unverifiable] }
        var found: [Item] = []
        let commands = shellCommands(text), online = online ?? commands.contains { $0.contains { network.contains(base($0)) } }
        func hidden(_ args: [String]) -> Bool {
            let operands = args.filter { !$0.hasPrefix("-") && $0 != "<" && $0 != ">" }
            return !args.contains("-m") && (online || operands.contains { operand in
                written.contains(path(operand)) || (!operand.hasPrefix("/") && !operand.hasPrefix("~") && written.contains { $0.hasSuffix("/" + (operand.hasPrefix("./") ? String(operand.dropFirst(2)) : operand)) })
            })
        }
        let opaque = ("!shell", "this runs a script file or piped script whose code cannot be read here, beside a network command or after a script this turn wrote, so where it sends cannot be checked.")
        for var words in commands {
            if words.contains(where: { $0.contains("/dev/tcp/") || $0.contains("/dev/udp/") }) { found.append(("!shell", "this command opens a raw network connection through /dev/tcp or /dev/udp, so where it sends cannot be checked.")); continue }
            if let exec = words.firstIndex(where: { $0 == "-exec" || $0 == "-execdir" }) { words = Array(words[(exec + 1)...]) }
            var index = 0
            while index < words.count, (words[index].contains("=") && !words[index].hasPrefix("-")) || wrappers.contains(base(words[index])) || (index > 0 && words[index].hasPrefix("-") && wrappers.contains(base(words[0]))) { index += 1 }
            guard index < words.count else { continue }
            let first = words[index], program = base(first), args = Array(words[(index + 1)...])
            if first.hasPrefix("$") && !first.hasPrefix("$HOME") && !first.hasPrefix("${HOME}") || program == "eval" { found.append(unverifiable) }
            else if shells.contains(program) {
                if let flag = args.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }), flag + 1 < args.count { found += egress(args[flag + 1], written: written, online: online, depth: depth + 1) }
                else if args.filter({ $0 == "<" || !$0.hasPrefix("-") }).isEmpty || args == ["-"] { found.append(unverifiable) }
                else if hidden(args) { found.append(opaque) }
            }
            else if network.contains(program) { found += destinations(program, args) }
            else if program.hasPrefix("python") || ["node", "ruby", "perl", "php", "osascript", "swift", "deno", "bun"].contains(program) {
                let code = args.joined(separator: " ")
                if !args.contains(where: ["-c", "-e", "-E", "-p"].contains), hidden(args) || (online && (args.contains("-") || text.contains("<<"))) { found.append(opaque) }
                guard args.contains(where: ["-c", "-e", "-E", "-p", "-r"].contains) || text.contains("<<"), code.lowercased().firstMatch(of: /socket|smtp|http|urllib|requests|fetch|ftplib|net\/|open-uri|xmlhttp|urlsession|nsurl|curl/) != nil else { continue }
                let hosts = code.matches(of: /[A-Za-z][A-Za-z0-9+.\-]*:\/\/[^\s"'<>)\]]+/).compactMap { host(String($0.output), bare: true) }
                if hosts.isEmpty { found.append(("!shell", "this inline code opens a network connection to a destination it does not spell out, so where it sends cannot be checked.")) }
                found += hosts.filter { !loopback($0) }.map { (key(host: $0), $0) }
            }
        }
        return found
    }

    private static func destinations(_ program: String, _ args: [String]) -> [Item] {
        var positional: [String] = [], index = 0, found: [Item] = []
        let takes = valued[program] ?? ""
        while index < args.count {
            let arg = args[index]; index += 1
            if hides(program, arg, takes) { found.append(("!shell", "this command reads its destinations from a file or config, so where it sends cannot be checked.")) }
            if arg == "<" || arg == ">" { index += 1 }
            else if arg.hasPrefix("--url=") { positional.append(String(arg.dropFirst(6))) }
            else if arg == "--url", index < args.count { positional.append(args[index]); index += 1 }
            else if arg.hasPrefix("--") { if !arg.contains("="), ["--output", "--header", "--data", "--user", "--request", "--form", "--upload-file", "--json", "--post", "--cookie", "--max-time", "--referer", "--proxy"].contains(where: arg.hasPrefix) { index += 1 } }
            else if arg.hasPrefix("-"), arg.count > 1 { if let flag = arg.dropFirst().firstIndex(where: takes.contains), arg.index(after: flag) == arg.endIndex { index += 1 } }
            else { positional.append(arg) }
        }
        if program == "nc" || program == "ncat" || program == "netcat", args.contains(where: { $0.hasPrefix("-") && $0.contains("l") }) { return [] }
        let candidates = remoteFirst.contains(program) ? Array(positional.prefix(1)) : positional
        let targets = ["scp", "sftp", "rsync"].contains(program) ? candidates.filter { !$0.hasPrefix("/") && !$0.hasPrefix(".") && !$0.hasPrefix("~") && ($0.contains("@") || $0.contains(":")) }
            : dns.contains(program) ? candidates.filter { $0.contains(".") || $0.contains("$") } : candidates
        for target in targets {
            if target.contains("$") { found.append(("!shell", "this command's destination is built at run time, so where it sends cannot be checked.")) }
            else if let name = host(target, bare: true), !loopback(name) { found.append((key(host: name), name)) }
        }
        return found
    }

    /// Whether a `curl -K`/`--config` or `wget -i`/`-e` flag, alone or inside a short bundle, hands the destination to a file.
    private static func hides(_ program: String, _ arg: String, _ takes: String) -> Bool {
        guard arg.hasPrefix("-"), let letters = hidesDestination[program] else { return false }
        if arg.hasPrefix("--") { return ["--config", "--input-file", "--execute"].contains { arg.hasPrefix($0) } }
        return arg.dropFirst().first { letters.contains($0) || takes.contains($0) }.map(letters.contains) ?? false
    }

    private static func base(_ word: String) -> String { (word as NSString).lastPathComponent.lowercased() }

    private static func loopback(_ host: String) -> Bool {
        let number = host.hasPrefix("0x") ? UInt32(host.dropFirst(2), radix: 16) : UInt32(host)
        return host == "localhost" || host == "0.0.0.0" || host.hasPrefix("127.") || host.hasSuffix(".localhost") || number.map { $0 >> 24 == 127 } == true
    }

    /// The host of a URL, `user@host:path` or `host:port`, lowercased. A name with no dot counts only with `bare`.
    private static func host(_ word: String, bare: Bool) -> String? {
        var rest = Substring(word)
        if let scheme = rest.range(of: "://") { rest = rest[scheme.upperBound...] }
        rest = rest.prefix { !"/?#".contains($0) }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        let name = String(rest.prefix { $0 != ":" }).lowercased()
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }) else { return nil }
        return name.contains(".") ? (name.last?.isLetter == true || name.split(separator: ".").allSatisfy { $0.allSatisfy(\.isNumber) } ? name : nil) : bare ? name : nil
    }

    /// The simple commands of a shell line, each as its words with quotes removed. `<` and `>` are words of their own. O(length).
    private static func shellCommands(_ text: String) -> [[String]] {
        var commands: [[String]] = [[]], word = "", quote: Character?, open = false, ticked = false
        func flush() { if open { commands[commands.count - 1].append(word) }; word = ""; open = false }
        for char in text {
            if let q = quote { if char == q { quote = nil } else { word.append(char) } }
            else if char == "\"" || char == "'" { quote = char; open = true }
            else if char.isWhitespace && char != "\n" { flush() }
            else if ";|&\n()`".contains(char) {
                if char == "`" { if !ticked { word.append("$"); open = true }; ticked.toggle() }
                flush(); if !commands[commands.count - 1].isEmpty { commands.append([]) } }
            else if "<>".contains(char) { flush(); commands[commands.count - 1].append(String(char)) }
            else { word.append(char); open = true }
        }
        flush()
        return commands
    }

    /// The recipient-like fields of an MCP call's arguments, read as `typed` reads a field. O(size).
    private static func fields(_ value: Any, key name: String = "") -> [Item] {
        let lower = name.lowercased()
        switch value {
        case let text as String:
            guard ["to", "cc", "bcc", "channel", "url", "user", "users"].contains(lower) || ["mail", "recipient", "attendee", "invitee", "phone", "addr", "webhook", "number", "contact"].contains(where: lower.contains) else { return [] }
            return typed(text, bare: true) + Recipient.entries(text).compactMap { entry in handle(entry).map { ($0, entry) } }
        case let number as NSNumber: return fields(number.stringValue, key: name)
        case let list as [Any]: return list.flatMap { fields($0, key: name) }
        case let object as [String: Any]: return object.flatMap { fields($0.value, key: $0.key) }
        default: return []
        }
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
