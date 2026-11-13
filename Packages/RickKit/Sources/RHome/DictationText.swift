import Foundation

/// Where the caret is in the target field. `before` is nil when the field could not be read.
public struct CaretContext: Sendable, Equatable {
    public var before: String?
    public var after: String

    public init(before: String?, after: String = "") {
        self.before = before
        self.after = after
    }
}

/// On-device text steps between the speech engine and the field.
public enum DictationText {
    /// Shortcuts run first so a trigger is matched against the words as spoken, before "comma" and the like become symbols.
    public static func process(_ text: String, context: CaretContext?, settings: DictationSettings) -> String {
        var (result, expansions) = expandShortcuts(text, settings.shortcuts)
        if settings.spokenPunctuation { result = spokenPunctuation(result) }
        return restore(spacing(result, context: context, dictionary: settings.dictionary), expansions)
    }

    // MARK: Shortcuts

    /// Stands in for an expansion while punctuation and spacing run, so the expansion is inserted exactly as written.
    private static let mark: Character = "\u{FFFC}"

    /// Replaces each trigger with its expansion: whole words, case-insensitive, longest trigger first, one pass (an expansion is never matched again).
    public static func applyShortcuts(_ text: String, _ shortcuts: [DictationShortcut]) -> String {
        let (marked, expansions) = expandShortcuts(text, shortcuts)
        return restore(marked, expansions)
    }

    private static func restore(_ text: String, _ expansions: [String]) -> String {
        guard !expansions.isEmpty else { return text }
        var next = expansions.makeIterator()
        return text.reduce(into: "") { $0 += $1 == mark ? (next.next() ?? "") : String($1) }
    }

    /// `text` with each trigger replaced by `mark`, and the expansions in order. A `mark` already in `text` is dropped.
    /// O(n * L) dictionary lookups for n words and L the most words in a trigger; the shortcut count does not enter.
    private static func expandShortcuts(_ text: String, _ shortcuts: [DictationShortcut]) -> (text: String, expansions: [String]) {
        var table: [String: String] = [:]
        var longest = 0
        for shortcut in shortcuts.prefix(DictationSettings.maxShortcuts) {
            guard shortcut.hasSpeakableTrigger else { continue }
            let chars = Array(shortcut.trigger)
            let words = wordRanges(chars).map { String(chars[$0]).lowercased() }
            guard !words.isEmpty else { continue }
            let key = words.joined(separator: " ")
            if table[key] == nil { table[key] = String(shortcut.expansion.prefix(DictationSettings.maxShortcutExpansion)) }
            longest = max(longest, words.count)
        }
        guard !table.isEmpty else { return (text, []) }
        let chars = Array(text.filter { $0 != mark })
        let ranges = wordRanges(chars)
        let lowered = ranges.map { String(chars[$0]).lowercased() }
        let joinable = (0..<max(ranges.count - 1, 0)).map { k in chars[ranges[k].upperBound..<ranges[k + 1].lowerBound].allSatisfy(\.isWhitespace) }
        var result = ""
        var expansions: [String] = []
        var copied = 0
        var i = 0
        while i < ranges.count {
            var reach = 1
            while reach < longest, i + reach < ranges.count, joinable[i + reach - 1] { reach += 1 }
            var matched = false
            for count in stride(from: reach, through: 1, by: -1) {
                guard let expansion = table[lowered[i..<i + count].joined(separator: " ")] else { continue }
                result += String(chars[copied..<ranges[i].lowerBound]) + String(mark)
                expansions.append(expansion)
                copied = ranges[i + count - 1].upperBound
                i += count
                matched = true
                break
            }
            if !matched { i += 1 }
        }
        return (result + String(chars[copied...]), expansions)
    }

    private static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    /// Runs of letters and digits; an apostrophe between two of them stays inside the word.
    private static func wordRanges(_ chars: [Character]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start: Int?
        for (i, c) in chars.enumerated() {
            let inside = isWordChar(c) || ((c == "'" || c == "\u{2019}") && start != nil && i + 1 < chars.count && isWordChar(chars[i + 1]))
            if inside { start = start ?? i } else if let s = start { ranges.append(s..<i); start = nil }
        }
        if let s = start { ranges.append(s..<chars.count) }
        return ranges
    }

    // MARK: Spoken punctuation

    private struct Symbol {
        let text: String
        let glueBefore: Bool
        let glueAfter: Bool
    }

    private static let symbols: [String: Symbol] = [
        "comma": Symbol(text: ",", glueBefore: true, glueAfter: false),
        "period": Symbol(text: ".", glueBefore: true, glueAfter: false),
        "full stop": Symbol(text: ".", glueBefore: true, glueAfter: false),
        "question mark": Symbol(text: "?", glueBefore: true, glueAfter: false),
        "exclamation point": Symbol(text: "!", glueBefore: true, glueAfter: false),
        "exclamation mark": Symbol(text: "!", glueBefore: true, glueAfter: false),
        "colon": Symbol(text: ":", glueBefore: true, glueAfter: false),
        "semicolon": Symbol(text: ";", glueBefore: true, glueAfter: false),
        "new line": Symbol(text: "\n", glueBefore: true, glueAfter: true),
        "new paragraph": Symbol(text: "\n\n", glueBefore: true, glueAfter: true),
        "open quote": Symbol(text: "\"", glueBefore: false, glueAfter: true),
        "close quote": Symbol(text: "\"", glueBefore: true, glueAfter: false),
        "dash": Symbol(text: "-", glueBefore: false, glueAfter: false),
        "hyphen": Symbol(text: "-", glueBefore: true, glueAfter: true),
    ]
    /// "the period of time", "a new line of code": a determiner before, or a copula after, means the word is being used as a word.
    private static let wordBefore: Set<String> = ["the", "a", "an", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our", "their", "of", "each", "every"]
    private static let wordAfter: Set<String> = ["of", "is", "was", "are", "were"]
    private static let engineMarks: Set<Character> = [",", ".", "?", "!", ";", ":"]

    /// Turns a spoken symbol word into the symbol. A word is converted only when the word before it is not a determiner and the word after it is
    /// not "of"/"is"/"was"/"are"/"were" (or starts with a capital), and the engine left no different punctuation on it or just before it.
    /// Tokens are split on spaces. O(n) for n words.
    public static func spokenPunctuation(_ text: String) -> String {
        let tokens = text.split(separator: " ")
        let cores = tokens.map { $0.reversed().drop(while: { engineMarks.contains($0) }).reversed().map(String.init).joined() }
        let trails = zip(tokens, cores).map { String($0.dropFirst($1.count)) }
        let lowered = cores.map { $0.lowercased() }
        var pieces: [(text: String, glueBefore: Bool, glueAfter: Bool)] = []
        var converted = false
        var i = 0
        while i < tokens.count {
            var symbol: Symbol?
            var count = 1
            for length in [2, 1] where i + length <= tokens.count && trails[i..<i + length - 1].allSatisfy(\.isEmpty) {
                if let found = symbols[lowered[i..<i + length].joined(separator: " ")], accepts(found, at: i, length: length, tokens: tokens, lowered: lowered, trails: trails) {
                    symbol = found
                    count = length
                    break
                }
            }
            if let symbol {
                pieces.append((symbol.text, symbol.glueBefore, symbol.glueAfter))
                converted = true
            } else {
                pieces.append((String(tokens[i]), false, false))
            }
            i += count
        }
        guard converted else { return text }
        var result = ""
        var previousGlue = true
        for piece in pieces {
            if !(previousGlue || piece.glueBefore) { result += " " }
            result += piece.text
            previousGlue = piece.glueAfter
        }
        return result
    }

    private static func accepts(_ symbol: Symbol, at i: Int, length: Int, tokens: [Substring], lowered: [String], trails: [String]) -> Bool {
        let last = i + length - 1
        let mark = symbol.text.count == 1 ? symbol.text.first : nil
        if let own = trails[last].first, trails[last].count > 1 || (own != mark && !(own == "." || own == ",")) { return false }
        if i > 0 {
            if wordBefore.contains(lowered[i - 1]) { return false }
            if let mark, trails[i - 1].last == mark { return false }
        }
        guard last + 1 < tokens.count else { return true }
        return tokens[last + 1].first?.isUppercase == true || !wordAfter.contains(lowered[last + 1])
    }

    // MARK: Spacing and capitalization

    private static let noSpaceBefore: Set<Character> = [",", ".", ";", ":", "?", "!", ")", "]", "}", "%", "\u{201D}", "\u{2019}", "\u{00BB}", "\u{2026}"]
    private static let openers: Set<Character> = ["(", "[", "{", "\u{201C}", "\u{2018}", "\u{00AB}", "\u{00BF}", "\u{00A1}", "\""]
    private static let closers: Set<Character> = [")", "]", "}", "\u{201D}", "\u{2019}", "\u{00BB}", "\""]
    private static let sentenceEnds: Set<Character> = [".", "!", "?", "\u{2026}"]

    /// Fits an insert to the caret: one space between words, none before punctuation, a leading space unless the caret is at the start, after
    /// whitespace or after an opening bracket or quote, a capital after a sentence end or at the start (lowercase mid-sentence unless the word
    /// is all caps, mixed case, "I", or in the dictionary), and a trailing space only before a letter. A nil context or unreadable `before`
    /// leaves the text unchanged. O(n + dictionary).
    public static func spacing(_ text: String, context: CaretContext?, dictionary: [String] = []) -> String {
        guard let context, let before = context.before else { return text }
        var chars: [Character] = []
        var pendingSpace = false
        var afterEnd = false
        var spaceSeen = false
        for c in text {
            if c.isWhitespace {
                if c.isNewline {
                    pendingSpace = false
                    chars.append(c)
                } else if let last = chars.last, !last.isNewline {
                    pendingSpace = true
                }
                if afterEnd { spaceSeen = true }
                continue
            }
            if pendingSpace && !noSpaceBefore.contains(c) { chars.append(" ") }
            pendingSpace = false
            var c = c
            if afterEnd && spaceSeen && c.isLetter { c = recased(c, upper: true) }
            if sentenceEnds.contains(c) {
                afterEnd = true
                spaceSeen = false
            } else if !(afterEnd && !spaceSeen && closers.contains(c)) {
                afterEnd = false
            }
            chars.append(c)
        }
        guard let first = chars.first(where: { !$0.isWhitespace }) else { return text }

        if let index = chars.firstIndex(where: { !openers.contains($0) }), chars[index].isLetter {
            if startsSentence(before) {
                chars[index] = recased(chars[index], upper: true)
            } else if chars[index].isUppercase, isPlainWord(chars[index...]) {
                let known = Set(dictionary.compactMap { $0.split(separator: " ").first?.lowercased() })
                if !known.contains(String(chars[index...].prefix(while: { isWordChar($0) || $0 == "'" })).lowercased()) { chars[index] = recased(chars[index], upper: false) }
            }
        }

        let lead = chars.first?.isNewline == false && !noSpaceBefore.contains(first) && needsSpace(after: before)
        let trail = context.after.first?.isLetter == true && chars.last?.isWhitespace == false
        return (lead ? " " : "") + String(chars) + (trail ? " " : "")
    }

    private static func recased(_ c: Character, upper: Bool) -> Character {
        let changed = upper ? c.uppercased() : c.lowercased()
        return changed.count == 1 ? Character(changed) : c
    }

    private static func startsSentence(_ before: String) -> Bool {
        let trailing = before.reversed().prefix(while: \.isWhitespace)
        if trailing.contains(where: \.isNewline) { return true }
        var head = before.dropLast(trailing.count)
        while let last = head.last, closers.contains(last) || openers.contains(last) { head.removeLast() }
        return head.last.map(sentenceEnds.contains) ?? true
    }

    /// Capitalized first word followed by only lowercase letters: "Hello", not "NASA", "iPhone", "I", "I'm".
    private static func isPlainWord(_ rest: ArraySlice<Character>) -> Bool {
        let word = rest.prefix(while: { isWordChar($0) || $0 == "'" })
        return word.count > 1 && word.dropFirst().allSatisfy(\.isLowercase)
    }

    private static func needsSpace(after before: String) -> Bool {
        guard let last = before.last, !last.isWhitespace else { return false }
        if last == "\"" { let prior = before.dropLast().last; return !(prior == nil || prior!.isWhitespace || openers.contains(prior!)) }
        return !openers.contains(last)
    }
}
