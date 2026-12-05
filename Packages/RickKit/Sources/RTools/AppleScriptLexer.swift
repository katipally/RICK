import Foundation
import RToolsCore

public enum AppleScriptToken: Equatable, Sendable {
    /// Lowercased: AppleScript words are case-insensitive.
    case word(String)
    /// The text between the quotes, escapes left as written.
    case string(String)
    case number(String)
    case symbol(Character)
    case newline
}

/// Reads AppleScript the way the compiler splits it: comments dropped, strings kept whole, everything else a word, number or symbol.
/// Nil when the source has anything this reader cannot vouch for: an unterminated string or comment, `«...»` raw codes, `|name|` escapes,
/// or a character AppleScript does not need. Strings and comments are decided in the same left-to-right pass, so one cannot hide the other.
public enum AppleScriptLexer {
    static let symbols: Set<Unicode.Scalar> = ["&", "(", ")", ",", ":", "{", "}", "+", "-", "*", "/", "^", "=", "<", ">", "'", "≠", "≤", "≥", "÷"]

    /// O(length of source).
    public static func tokens(_ source: String) -> [AppleScriptToken]? {
        let s = Array(source.unicodeScalars)
        var out: [AppleScriptToken] = [], i = 0
        func at(_ k: Int) -> Unicode.Scalar? { k < s.count ? s[k] : nil }
        func isLetter(_ c: Unicode.Scalar) -> Bool { (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c == "_" }
        func isDigit(_ c: Unicode.Scalar) -> Bool { c >= "0" && c <= "9" }
        func skipLine() { while let c = at(i), c != "\n", c != "\r" { i += 1 } }
        while let c = at(i) {
            switch c {
            case " ", "\t": i += 1
            case "\n", "\r": if out.last != .newline { out.append(.newline) }; i += 1
            case "\"":
                var j = i + 1
                while true {
                    guard let d = at(j) else { return nil }
                    if d == "\\" { guard at(j + 1) != nil else { return nil }; j += 2 } else if d == "\"" { break } else { j += 1 }
                }
                out.append(.string(String(String.UnicodeScalarView(s[(i + 1)..<j])))); i = j + 1
            case "-" where at(i + 1) == "-": skipLine()
            case "#": skipLine()
            case "(" where at(i + 1) == "*":
                var depth = 1, j = i + 2
                while depth > 0 {
                    guard let d = at(j) else { return nil }
                    // The compiler reads quotes and line comments inside a block comment too, so a comment holding either is refused rather than guessed at.
                    if d == "\"" || d == "#" || (d == "-" && at(j + 1) == "-") { return nil }
                    if d == "(", at(j + 1) == "*" { depth += 1; j += 2 } else if d == "*", at(j + 1) == ")" { depth -= 1; j += 2 } else { j += 1 }
                }
                i = j
            case "¬":
                i += 1
                while let d = at(i), d == " " || d == "\t" { i += 1 }
                guard let d = at(i), d == "\n" || d == "\r" else { return nil }
                i += 1
            case _ where isLetter(c):
                var j = i
                while let d = at(j), isLetter(d) || isDigit(d) { j += 1 }
                out.append(.word(String(String.UnicodeScalarView(s[i..<j])).lowercased())); i = j
            case _ where isDigit(c):
                var j = i
                while let d = at(j), isDigit(d) { j += 1 }
                if at(j) == ".", let d = at(j + 1), isDigit(d) { j += 1; while let d = at(j), isDigit(d) { j += 1 } }
                if let e = at(j), e == "e" || e == "E" {
                    var k = j + 1
                    if let sign = at(k), sign == "+" || sign == "-" { k += 1 }
                    if let d = at(k), isDigit(d) { j = k; while let d = at(j), isDigit(d) { j += 1 } }
                }
                out.append(.number(String(String.UnicodeScalarView(s[i..<j])))); i = j
            case "<" where at(i + 1) == "<", ">" where at(i + 1) == ">": return nil
            case _ where symbols.contains(c): out.append(.symbol(Character(c))); i += 1
            default: return nil
            }
        }
        return out
    }

    /// The script as lowercase words, numbers and symbols with every string reduced to `""`. Nil when `tokens` is.
    public static func code(_ script: String) -> String? {
        tokens(script)?.map {
            switch $0 {
            case .word(let text), .number(let text): text
            case .string: "\"\""
            case .symbol(let symbol): String(symbol)
            case .newline: "\n"
            }
        }.joined(separator: " ")
    }
}

/// The words a script may use, besides AppleScript's own grammar: the terms of one app's scripting dictionary, as lowercase word sequences.
/// Commands (and their parameters) are kept apart from nouns (classes, properties, elements, enumerators) so a read-only check can refuse every verb.
public struct ScriptTerms: Sendable, Equatable {
    public static let none = ScriptTerms()
    static let maxWords = 6

    private(set) var nouns: Set<String> = []
    private(set) var verbs: Set<String> = []
    private var longest = 1

    public init(nouns: [String] = [], verbs: [String] = []) {
        let verbs = Set(verbs.compactMap(Self.phrase)), nouns = Set(nouns.compactMap(Self.phrase).flatMap { [$0, Self.plural($0)] }).subtracting(verbs)
        self.verbs = verbs; self.nouns = nouns
        longest = (verbs.union(nouns).map { $0.split(separator: " ").count }.max() ?? 1)
    }

    /// Reads the names out of `sdef` XML. Hidden terms count: the script runs against the real dictionary.
    public init(sdefXML xml: String) {
        var nouns: [String] = [], verbs: [String] = [], verbContext = false
        for tag in xml.matches(of: /<([A-Za-z][\w\-]*)\s([^>]*)>/) {
            let kind = String(tag.output.1), attributes = String(tag.output.2)
            let named = Dictionary(attributes.matches(of: /\b(\w+)="([^"]*)"/).map { (String($0.output.1), String($0.output.2)) }, uniquingKeysWith: { first, _ in first })
            func value(_ key: String) -> String? { named[key] }
            switch kind {
            case "command", "event": verbContext = true; verbs += value("name").map { [$0] } ?? []
            case "parameter": verbs += value("name").map { [$0] } ?? []
            case "responds-to": verbs += (value("command") ?? value("name")).map { [$0] } ?? []
            case "class", "class-extension", "record-type", "value-type": verbContext = false; nouns += [value("name"), value("plural"), value("extends")].compactMap { $0 }
            case "property", "enumeration", "enumerator": nouns += value("name").map { [$0] } ?? []
            case "element": nouns += value("type").map { [$0] } ?? []
            case "synonym": (verbContext ? { verbs += $0 } : { nouns += $0 })(value("name").map { [$0] } ?? [])
            default: break
            }
        }
        self.init(nouns: nouns, verbs: verbs)
    }

    /// Words AppleScript uses for itself. Everything else must come from the dictionary.
    static let readGrammar: Set<String> = [
        "get", "return", "count", "exists", "of", "in", "the", "a", "an", "its", "it", "every", "whose", "where", "first", "last", "middle", "some", "index", "item", "items",
        "and", "or", "not", "is", "contains", "contain", "equal", "equals", "greater", "less", "than", "begins", "ends", "begin", "end", "starts", "as", "text", "string",
        "integer", "real", "number", "boolean", "list", "record", "date", "true", "false", "missing", "value", "id", "from", "thru", "through", "to", "by", "front", "back",
        "rest", "character", "characters", "word", "words", "paragraph", "paragraphs", "result", "tab", "linefeed", "space", "quote", "pi", "div", "mod", "class", "length",
    ]
    static let appGrammar = readGrammar.union([
        "tell", "on", "run", "set", "if", "then", "else", "repeat", "with", "while", "times", "exit", "try", "error", "new", "properties", "at", "before", "after", "beginning", "into", "for", "each",
        "make", "delete", "move", "duplicate", "copy", "current", "delimiters", "log", "considering", "ignoring", "case", "without",
    ])
    /// StandardAdditions verbs, which the compiler reads as commands, so a script never gets to declare one as its own variable and then use it as a word.
    static let standardVerbs: Set<String> = ["read", "write", "info", "say", "beep", "delay", "open", "close", "choose", "display", "do", "mount", "path", "clipboard", "system", "load", "store", "summarize", "volume"]
    /// Never usable, even when an app's dictionary uses the word: each opens a way out of the app (shell, other scripts, other apps, files, frameworks, the script's own app).
    static let forbiddenWords: Set<String> = [
        "app", "script", "scripts", "shell", "osascript", "posix", "alias", "eof", "using", "use", "access", "framework", "frameworks", "me", "my", "load", "store",
    ]

    /// A dictionary term as a lowercase word sequence, or nil when it cannot be matched safely (odd characters, too long, or a forbidden word).
    private static func phrase(_ term: String) -> String? {
        let words = term.lowercased().split(whereSeparator: \.isWhitespace)
        guard (1...maxWords).contains(words.count), words.allSatisfy({ $0.wholeMatch(of: /[a-z_][a-z0-9_]*/) != nil && !forbiddenWords.contains(String($0)) && $0 != "application" }) else { return nil }
        return words.joined(separator: " ")
    }

    private static func plural(_ phrase: String) -> String {
        guard let last = phrase.split(separator: " ").last else { return phrase }
        let head = phrase.dropLast(last.count)
        if last.hasSuffix("y"), last.count > 1, !"aeiou".contains(last.dropLast().last!) { return head + last.dropLast() + "ies" }
        return head + last + (["s", "x", "z"].contains(where: last.hasSuffix) || last.hasSuffix("ch") || last.hasSuffix("sh") ? "es" : "s")
    }

    /// Names every reason the tokens cannot run, empty when they can. With `bundleID`: an app script, whose words are AppleScript grammar, this app's terms, or variables
    /// the script declares, and whose only app reference is `tell application id "<bundleID>"`. Without: a read-only script, which may use grammar for reading and the app's nouns only.
    /// O(n * maxWords) hash lookups for n tokens.
    public func problems(_ tokens: [AppleScriptToken], bundleID: String?) -> [String] {
        var problems: [String] = []
        let grammar = bundleID == nil ? Self.readGrammar : Self.appGrammar
        let allowed = bundleID == nil ? nouns : nouns.union(verbs)
        let variables = bundleID == nil ? [] : Self.declared(tokens)
        var unknown: [String] = [], targeted = false, k = 0
        while k < tokens.count {
            switch tokens[k] {
            case .symbol(let symbol) where !"&(),:{}+-*/^=<>≠≤≥÷".contains(symbol): problems.append("the symbol \(symbol) is not allowed"); k += 1
            case .word(let word) where Self.forbiddenWords.contains(word): problems.append("\"\(word)\" is not allowed in a script"); k += 1
            case .word("application"):
                guard let bundleID, k > 0, tokens[k - 1] == .word("tell"), k + 2 < tokens.count, tokens[k + 1] == .word("id"), tokens[k + 2] == .string(bundleID) else {
                    problems.append("application may only appear as tell application id \"\(bundleID ?? "...")\""); k += 1; continue
                }
                if k + 3 < tokens.count, case .symbol = tokens[k + 3] { problems.append("the application id must be one plain string"); k += 1; continue }
                targeted = true; k += 3
            case .word:
                var matched = 0
                for length in stride(from: min(longest, tokens.count - k), through: 1, by: -1) {
                    let words = tokens[k..<(k + length)].compactMap { token -> String? in if case .word(let w) = token { return w }; return nil }
                    if words.count == length, allowed.contains(words.joined(separator: " ")) { matched = length; break }
                }
                if matched == 0, case .word(let word) = tokens[k], !grammar.contains(word), !variables.contains(word) { unknown.append(word) }
                k += max(matched, 1)
            default: k += 1
            }
        }
        if bundleID != nil, !targeted { problems.append("the script needs tell application id \"\(bundleID ?? "")\"") }
        var seen = Set<String>()
        let distinct = unknown.filter { seen.insert($0).inserted }
        if !distinct.isEmpty { problems.append("words that are not in this app's scripting dictionary: " + distinct.prefix(6).joined(separator: ", ")) }
        return problems
    }

    /// The names a script gives its own values: `set X to`, `copy ... to X`, `repeat with X in|from`, `on run X`, `on error X number Y`, and a handler `on|to X(a, b)` with its parameters.
    /// Grammar, forbidden words, `application` and StandardAdditions verbs never count, so a declaration cannot turn one of them into an allowed word. O(n) for n tokens.
    static func declared(_ tokens: [AppleScriptToken]) -> Set<String> {
        var names = Set<String>()
        for line in tokens.split(separator: .newline) {
            let line = Array(line)
            let w = line.map { token -> String? in if case .word(let word) = token { word } else { nil } }
            for i in w.indices where w[i] == "set" && i + 2 < w.count && w[i + 2] == "to" { names.insert(w[i + 1] ?? "") }
            for i in w.indices where w[i] == "repeat" && i + 3 < w.count && w[i + 1] == "with" && ["in", "from"].contains(w[i + 3]) { names.insert(w[i + 2] ?? "") }
            if w.first == "copy", let to = w.lastIndex(of: "to"), to == w.count - 2 { names.insert(w[to + 1] ?? "") }
            if w.starts(with: ["on", "run"]) || w.starts(with: ["on", "error"]) { names.formUnion(w.dropFirst(2).compactMap { $0 }) }
            if w.first == "on" || w.first == "to", w.count > 2, line[2] == .symbol("(") { names.formUnion(w.dropFirst().compactMap { $0 }) }
        }
        return names.filter { !$0.isEmpty && $0 != "application" && !forbiddenWords.contains($0) && !appGrammar.contains($0) && !standardVerbs.contains($0) }
    }
}

/// An app's dictionary terms, read once per app version. Fails closed: nil when the dictionary cannot be read.
public actor SdefTermsCache {
    public static let shared = SdefTermsCache()
    private var cache: [String: ScriptTerms] = [:]

    /// Keyed by app path and the modification times of the bundle and its Info.plist, so an update is picked up. O(1) on a hit.
    public func terms(of appURL: URL, process: any ProcessRunning) async -> ScriptTerms? {
        let stamp = { (url: URL) in ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast).timeIntervalSince1970 }
        let key = "\(appURL.resolvingSymlinksInPath().path)|\(stamp(appURL))|\(stamp(appURL.appendingPathComponent("Contents/Info.plist")))"
        if let hit = cache[key] { return hit }
        guard let result = try? await process.run(ProcessSpec("/usr/bin/sdef", [appURL.path], timeout: .seconds(20), maxBytes: 8_000_000)), result.status == 0, !result.timedOut, !result.output.isEmpty else { return nil }
        // `sdef` leaves the Cocoa standard suite (make, delete, close, ...) as an unresolved include, so read it in.
        let standard = result.output.contains("CocoaStandard.sdef") ? (try? String(contentsOfFile: "/System/Library/ScriptingDefinitions/CocoaStandard.sdef", encoding: .utf8)) ?? "" : ""
        let terms = ScriptTerms(sdefXML: result.output + standard)
        if cache.count >= 64 { cache.removeAll() }
        cache[key] = terms
        return terms
    }
}
