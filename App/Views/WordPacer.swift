import Foundation

/// Meters a streaming reply onto the screen. Words queue as snapshots arrive and a clock releases them at
/// `wordsPerSecond` plus the backlog over `drainTime`, final or not, so a burst or a long reply never lags and never lands at once:
/// a backlog of b words clears in about ln(1 + b / wordsPerSecond) drain times. The rate eases toward that target, so catching up speeds in and out. A word is released only after the whitespace behind it arrived, and a bold, code or link span only
/// whole, so what is on screen never reflows when the rest of a word or span arrives. Text is cut between characters,
/// never inside one, and each Han or kana character counts as a word because that text has no spaces.
/// While a voice speaks the reply, `advance` takes its pace instead, or stops at the words it has said, so the text keeps step with what is heard.
/// `update` costs O(new text) plus an O(n) memcmp append-only check; `advance` costs O(words released), whatever the total.
struct WordPacer {
    static let wordsPerSecond = 30.0
    /// Seconds over which the backlog adds to the rate.
    static let drainTime = 1.0
    /// Seconds the rate takes to follow most of a change in its target.
    static let ease = 0.25
    /// A span still open after this many words is treated as stray markup instead of stalling the reply.
    static let maxSpan = 12

    /// Markup that is open between two words. It never survives a line break.
    private struct Markup {
        var code = false, bold = false, link = 0
        var isOpen: Bool { code || bold || link != 0 }

        mutating func apply(_ c: Character, before: Character?, after: Character?) {
            switch c {
            case "`": code.toggle()
            case _ where code: break
            case "*", "_": if after == c, before != c { bold.toggle() }
            case "[": if link == 0 { link = 1 }
            case "]": if link == 1 { link = after == "(" ? 2 : 0 }
            case ")": if link == 2 { link = 0 }
            default: break
            }
        }
    }

    /// Text up to `end` (UTF-8 offset) that is released together, and the words it holds.
    private struct Unit { let end: Int; let words: Int }

    /// UTF-8 offset up to which text has been released.
    private(set) var shown = 0
    /// Words queued and not yet released.
    private(set) var backlog = 0
    /// Words released so far.
    private(set) var wordsShown = 0
    var isDrained: Bool { released == units.count }
    private(set) var isFinal = false

    private var seen = ""
    private var units: [Unit] = []
    private var released = 0
    private var credit = 1.0
    private var scanned = 0
    private var open = Markup()
    private var rate = WordPacer.wordsPerSecond

    /// Takes the newest cumulative text. Text that does not extend the last one is rescanned, keeping what is already shown.
    mutating func update(_ text: String, final: Bool) {
        let kept = Self.extends(text, seen) ? nil : shown
        if kept != nil { self = WordPacer() }
        seen = text
        isFinal = final
        scan()
        if let kept { release(through: kept) }
    }

    /// Releases at once the text up to UTF-8 `offset`, such as what a reply showed before its view was made again.
    mutating func release(through offset: Int) {
        while released < units.count, units[released].end <= offset { releaseNext() }
    }

    /// Lets `seconds` of the clock pass, releasing `pace` words a second when given, and never past `limit` words released in all,
    /// which a voice sets by how much of the reply it has said. Returns whether anything was released.
    @discardableResult
    mutating func advance(by seconds: Double, pace: Double? = nil, upTo limit: Double = .infinity) -> Bool {
        let ready = min(Double(backlog), max(0, limit - Double(wordsShown)))
        let target = Self.wordsPerSecond + ready / Self.drainTime
        rate = pace ?? rate + (target - rate) * min(1, seconds / Self.ease)
        credit += rate * seconds
        let before = released
        while released < units.count, Double(units[released].words) <= credit, Double(wordsShown + units[released].words) <= limit {
            credit -= Double(units[released].words)
            releaseNext()
        }
        if isDrained || Double(wordsShown + units[released].words) > limit { credit = min(credit, 1) }
        return released > before
    }

    /// Releases at once everything queued, or what fits within `limit` words released in all. Returns whether anything was released. O(units released).
    @discardableResult
    mutating func releaseAll(upTo limit: Double = .infinity) -> Bool {
        let before = released
        while released < units.count, Double(wordsShown + units[released].words) <= limit { releaseNext() }
        credit = min(credit, 1)
        return released > before
    }

    private mutating func releaseNext() {
        wordsShown += units[released].words
        backlog -= units[released].words
        shown = units[released].end
        released += 1
    }

    private static func extends(_ text: String, _ earlier: String) -> Bool {
        var text = text, earlier = earlier
        return text.withUTF8 { new in
            earlier.withUTF8 { old in old.isEmpty || new.count >= old.count && memcmp(new.baseAddress, old.baseAddress, old.count) == 0 }
        }
    }

    /// Words as the pacer counts them, so a spoken rate and a released rate share one unit.
    static func wordCount(_ text: String) -> Int {
        var count = 0, inWord = false
        for c in text {
            if c.isWhitespace { inWord = false }
            else if isLone(c) { count += 1; inWord = false }
            else if !inWord { count += 1; inWord = true }
        }
        return count
    }

    private static func isLone(_ c: Character) -> Bool {
        c.unicodeScalars.first.map { $0.properties.isIdeographic || (0x3040...0x30FF).contains($0.value) } ?? false
    }

    private mutating func scan() {
        let text = seen, end = text.endIndex
        var index = text.utf8.index(text.startIndex, offsetBy: scanned)
        var offset = scanned, words = 0, markup = open

        func skipSpace() {
            while index < end, text[index].isWhitespace {
                if text[index].isNewline { markup = Markup() }
                offset += text[index].utf8.count
                index = text.index(after: index)
            }
        }
        func commit() {
            units.append(Unit(end: offset, words: words))
            backlog += words
            scanned = offset
            open = markup
            words = 0
        }

        skipSpace()
        while index < end {
            var length = 0, lone = false
            var before: Character?
            while index < end, !text[index].isWhitespace {
                let c = text[index], next = text.index(after: index)
                if length > 0, Self.isLone(c) { break }
                markup.apply(c, before: before, after: next < end ? text[next] : nil)
                offset += c.utf8.count
                index = next
                length += 1
                before = c
                if Self.isLone(c) { lone = true; break }
            }
            guard index < end || lone || isFinal else { break }
            words += 1
            skipSpace()
            if words >= Self.maxSpan { markup = Markup() }
            if !markup.isOpen { commit() }
        }
        if isFinal, offset > scanned { commit() }
    }
}
