import Foundation

/// Meters a streaming reply onto the screen. Words queue as snapshots arrive and a clock releases them at
/// `wordsPerSecond`, faster as the backlog grows so a burst or a long reply never lags, and within `flushWindow` once the
/// stream is final. A word is released only after the whitespace behind it arrived, and a bold, code or link span only
/// whole, so what is on screen never reflows when the rest of a word or span arrives. Text is cut between characters,
/// never inside one, and each Han or kana character counts as a word because that text has no spaces.
/// While a voice speaks the reply, `advance` takes its pace instead, with no catch-up, so the text keeps step with what is heard.
/// `update` costs O(new text) plus an O(n) memcmp append-only check; `advance` costs O(words released), whatever the total.
struct WordPacer {
    static let wordsPerSecond = 30.0
    /// Backlog the base rate absorbs. Every word beyond it adds `catchUp` words per second.
    static let slack = 24
    static let catchUp = 2.0
    static let flushWindow = 0.3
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
    var isDrained: Bool { released == units.count }
    private(set) var isFinal = false

    private var seen = ""
    private var units: [Unit] = []
    private var released = 0
    private var credit = 1.0
    private var scanned = 0
    private var open = Markup()

    /// Time left to flush in, so a final stream empties its backlog at an even pace by the end of the window.
    private var flushLeft = WordPacer.flushWindow

    private func rate(over seconds: Double, pace: Double?) -> Double {
        if let pace { return pace }
        let paced = Self.wordsPerSecond + Double(max(0, backlog - Self.slack)) * Self.catchUp
        return isFinal ? max(paced, Double(backlog) / max(flushLeft, seconds)) : paced
    }

    /// Takes the newest cumulative text. Text that does not extend the last one is rescanned, keeping what is already shown.
    mutating func update(_ text: String, final: Bool) {
        let kept = Self.extends(text, seen) ? nil : shown
        if kept != nil { self = WordPacer() }
        seen = text
        isFinal = final
        scan()
        if let kept { while released < units.count, units[released].end <= kept { releaseNext() } }
    }

    /// Lets `seconds` of the clock pass, releasing `pace` words a second when given. Returns whether anything was released.
    @discardableResult
    mutating func advance(by seconds: Double, pace: Double? = nil) -> Bool {
        credit += rate(over: seconds, pace: pace) * seconds
        if isFinal, pace == nil { flushLeft -= seconds }
        let before = released
        while released < units.count, Double(units[released].words) <= credit {
            credit -= Double(units[released].words)
            releaseNext()
        }
        if isDrained { credit = min(credit, 1) }
        return released > before
    }

    private mutating func releaseNext() {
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
