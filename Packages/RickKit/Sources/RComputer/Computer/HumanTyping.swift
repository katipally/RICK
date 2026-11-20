import CoreGraphics
import Foundation

/// One character resolved to the keys that type it.
struct TypedKey: Equatable, Sendable {
    var character: Character
    var code: CGKeyCode
    var shift = false
    var option = false
    /// The text to deliver as a Unicode payload, for a character the layout has no key for and for a burst, which sends text rather than keys.
    var text: String?

    var isLetter: Bool { text == nil && character.isLetter }

    /// Whether a burst may carry it with its neighbours in one payload. A digit or symbol goes alone on its own key: Calculator reads the first character of an event only, which turned 64.5*18/100= into 61.
    var chunks: Bool { text != nil && (character.isLetter || character == " ") }

    /// Return and Tab are real keys, Return with its character as press_key sends it; a character with a stroke is typed on it; anything else is a payload on key code 0.
    /// `keymap` nil means every printable character is a payload.
    static func resolve(_ character: Character, keymap: KeyboardKeymap?) -> TypedKey {
        if let code = ComputerKeys.controlKey(for: character) { return TypedKey(character: character, code: code, text: NativeComputerInput.enterCharacters[code]) }
        if let stroke = keymap?.stroke(for: character) {
            return TypedKey(character: character, code: stroke.code, shift: stroke.shift, option: stroke.option)
        }
        return TypedKey(character: character, code: 0, text: String(character))
    }
}

/// One key transition of a typing run, due `at` seconds after the first.
struct KeyEvent: Equatable, Sendable {
    var at: TimeInterval
    var code: CGKeyCode
    var down: Bool
    /// Modifiers held when it is posted. A modifier's own event carries the state after the change.
    var flags: CGEventFlags
    var text: String?
    var isModifier: Bool
    /// The character it belongs to, so a player that stops partway knows how many were typed.
    var index: Int
    /// How many characters a text event carries from `index`.
    var span = 1
}

/// The keys of a typing run that are down right now, so a run that stops for any reason lets every one go.
struct HeldKeys {
    private var down: [CGKeyCode: KeyEvent] = [:]

    mutating func note(_ event: KeyEvent) { down[event.code] = event.down ? event : nil }

    /// The key-ups that undo what is down: keys before modifiers, so a held Shift does not leak into the last key's release.
    var releases: [KeyEvent] {
        down.values.sorted { ($0.isModifier ? 1 : 0, $0.code) < ($1.isModifier ? 1 : 0, $1.code) }.map { held in
            var up = held
            up.down = false
            up.flags = []
            return up
        }
    }
}

/// Plans a typing run at a person's rhythm: about 150 words a minute, faster on common letter pairs, slower around digits and symbols, pauses after
/// spaces and punctuation, keys held for a moment, an occasional next key down before the last is up, Shift and Option pressed as real keys and
/// held across neighbours that need them. Pure: no clock, no events.
enum HumanTyping {
    /// Mean time between key presses over ordinary prose, in seconds: 150 words of five characters a minute.
    static let baseInterval = 0.08
    /// Shrinks the key-to-key gap so that, with the pauses and the key-up floor added back, prose averages `baseInterval`. Measured over a long sample.
    private static let pace = 0.76
    /// Slips are modelled and switched off (0.02 turns them on): a neighbouring key, noticed at once, backspaced and retyped.
    static let typoRate = 0.0
    static let backspace: CGKeyCode = 51
    private static let bigrams: Set<String> = ["th", "he", "in", "er", "an", "re", "on", "at", "en", "nd", "ti", "es", "or", "te", "of", "ed", "is", "it", "al", "ar",
                                               "st", "to", "nt", "ng", "se", "ha", "as", "ou", "io", "le"]
    /// Keys in a row sit side by side whatever the layout prints on them, so a slip lands on the neighbour in this physical row.
    private static let rows: [[CGKeyCode]] = [[12, 13, 14, 15, 17, 16, 32, 34, 31, 35], [0, 1, 2, 3, 5, 4, 38, 40, 37], [6, 7, 8, 9, 11, 45, 46]]
    private static let pausing: Set<Character> = [".", ",", "!", "?", ";", ":"]

    /// Seconds one key of `count` takes at the base rate, with the headroom a text with many symbols and pauses needs. For budgets, not for timing.
    static func estimate(characters count: Int, base: TimeInterval = baseInterval) -> TimeInterval { Double(count) * base * 1.25 }

    /// O(keys log keys) for the sort, O(keys) otherwise.
    static func plan(_ keys: [TypedKey], seed: UInt64, base: TimeInterval = baseInterval, typoRate: Double = HumanTyping.typoRate) -> [KeyEvent] {
        var rng = SeededRandom(seed: seed)
        let scale = base / baseInterval
        var raw: [KeyEvent] = []
        var held: Set<CGKeyCode> = []
        var lastUp: [CGKeyCode: Double] = [:]
        var tempo = rng.lognormal(1, 0.1)
        var (prevDown, prevUp, prevHold) = (0.0, 0.0, 0.06)
        var previous: TypedKey?

        func tap(_ code: CGKeyCode, text: String?, at start: Double, hold: Double, index: Int) {
            raw.append(KeyEvent(at: start, code: code, down: true, flags: [], text: text, isModifier: false, index: index))
            raw.append(KeyEvent(at: start + hold, code: code, down: false, flags: [], text: text, isModifier: false, index: index))
        }
        func modifier(_ code: CGKeyCode, down: Bool, at time: Double, index: Int) {
            raw.append(KeyEvent(at: time, code: code, down: down, flags: [], text: nil, isModifier: true, index: index))
        }

        for (index, key) in keys.enumerated() {
            tempo = min(max(0.92 * tempo + 0.08 * rng.lognormal(1, 0.2), 0.75), 1.4)
            let symbol = !key.character.isLetter && key.character != " "
            var gap = base * pace * tempo * rng.lognormal(1, 0.22) * (previous.map { bigram($0.character, key.character) } ?? 1) * (symbol ? rng.uniform(1.2, 1.4) : 1)
            if let before = previous?.character {
                if before == " " {
                    gap += rng.lognormal(0.04, 0.015) * scale
                    if rng.chance(0.03) { gap += rng.lognormal(0.45, 0.15) * scale }
                }
                if pausing.contains(before) { gap += rng.lognormal(0.16, 0.06) * scale }
                if before == "\n" { gap += rng.lognormal(0.28, 0.09) * scale }
            }
            // Letters only: the next key goes down while the last is still held.
            let rolls = previous.map { $0.isLetter && key.isLetter && $0.code != key.code } ?? false
            let rolling = rolls && rng.chance(0.2)
            if rolling { gap = min(gap, prevHold * rng.uniform(0.45, 0.85)) }

            var down = previous == nil ? 0.05 : prevDown + gap
            if !rolling { down = max(down, prevUp + 0.004) }
            down = max(down, lastUp[key.code].map { $0 + 0.004 } ?? down)
            let needed = Set([key.shift ? KeyboardKeymap.shiftCode : nil, key.option ? KeyboardKeymap.optionCode : nil].compactMap { $0 })
            if needed != held {
                // The last key is up before a modifier changes, and a modifier is down a moment before its key.
                down = max(down, prevUp + 0.006)
                var settled = prevUp
                for code in held.subtracting(needed).sorted() {
                    settled = min(prevUp + rng.lognormal(0.018, 0.006), (prevUp + down) / 2)
                    modifier(code, down: false, at: settled, index: index)
                }
                for code in needed.subtracting(held).sorted() {
                    let pressed = max(down - min(max(rng.lognormal(0.032, 0.01), 0.015), 0.07), settled + 0.002)
                    modifier(code, down: true, at: pressed, index: index)
                    down = max(down, pressed + 0.015)
                }
                held = needed
            }

            if typoRate > 0, key.isLetter, rng.chance(typoRate), let wrong = neighbour(of: key.code, &rng) {
                let slipHold = hold(&rng)
                tap(wrong, text: nil, at: down, hold: slipHold, index: index)
                let fix = down + slipHold + rng.lognormal(0.26, 0.08)
                let fixHold = rng.lognormal(0.06, 0.012)
                tap(backspace, text: nil, at: fix, hold: fixHold, index: index)
                down = fix + fixHold + rng.lognormal(0.11, 0.025)
            }
            let keyHold = hold(&rng)
            tap(key.code, text: key.text, at: down, hold: keyHold, index: index)
            (prevDown, prevUp, prevHold) = (down, max(prevUp, down + keyHold), keyHold)
            lastUp[key.code] = down + keyHold
            previous = key
        }
        for code in held.sorted() { modifier(code, down: false, at: prevUp + rng.lognormal(0.02, 0.006), index: max(keys.count - 1, 0)) }

        let ordered = raw.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
        var flags = CGEventFlags()
        return ordered.map { event in
            var event = event
            if event.isModifier {
                let flag: CGEventFlags = event.code == KeyboardKeymap.shiftCode ? .maskShift : .maskAlternate
                if event.down { flags.insert(flag) } else { flags.remove(flag) }
            }
            event.flags = flags
            return event
        }
    }

    private static func hold(_ rng: inout SeededRandom) -> Double { min(max(rng.lognormal(0.06, 0.015), 0.03), 0.12) }

    private static func bigram(_ previous: Character, _ next: Character) -> Double {
        bigrams.contains(String([previous, next]).lowercased()) ? 0.7 : 1
    }

    private static func neighbour(of code: CGKeyCode, _ rng: inout SeededRandom) -> CGKeyCode? {
        guard let row = rows.first(where: { $0.contains(code) }), let at = row.firstIndex(of: code) else { return nil }
        let sides = [at - 1, at + 1].filter { row.indices.contains($0) }
        return sides.isEmpty ? nil : row[sides[Int(rng.next() % UInt64(sides.count))]]
    }
}

/// Plans a fast typing run for an app that drops nothing at speed: letters and spaces go out as Unicode payloads of several characters per key event, and every other
/// character, such as a digit, a sign or a point, goes alone on its own key with Shift or Option pressed as real keys. Pure: no clock, no events.
enum BurstTyping {
    /// Seconds between one key event and the next. Unmeasured: chosen inside the 8 to 12 ms Chromium needs between a key's down and up.
    static let gap = 0.010
    /// Most characters one event carries. Unmeasured.
    static let chunk = 4

    /// Seconds one character takes at worst, a key on its own, for budgets.
    static let perCharacter = 2 * gap

    /// Letters and spaces are payloads, and anything else follows the layout like `TypedKey.resolve`.
    static func resolve(_ character: Character, keymap: KeyboardKeymap?) -> TypedKey {
        TypedKey.resolve(character, keymap: character.isLetter || character == " " ? nil : keymap)
    }

    /// Each character as `resolve` has it, except the space that ends a line's marker (`# `, `- `, `[] `, `1. `): it is a key of its own, because a block editor turns the marker into
    /// a block on that keystroke, which a payload joined to the next letters never is. O(text).
    static func resolve(_ text: String, keymap: KeyboardKeymap?) -> [TypedKey] {
        var marker = true, length = 0
        return text.map { character in
            defer {
                if character.isNewline { (marker, length) = (true, 0) }
                else if character.isLetter || (character == " " && length > 0) { marker = false }
                else if character != " " { length += 1 }
            }
            return character == " " && marker && length > 0 ? TypedKey.resolve(character, keymap: keymap) : resolve(character, keymap: keymap)
        }
    }

    /// O(keys).
    static func plan(_ keys: [TypedKey]) -> [KeyEvent] {
        var events: [KeyEvent] = []
        var time = 0.05
        var at = 0
        var held: Set<CGKeyCode> = []
        var flags = CGEventFlags()
        func modifier(_ code: CGKeyCode, down: Bool, index: Int) {
            let flag: CGEventFlags = code == KeyboardKeymap.shiftCode ? .maskShift : .maskAlternate
            if down { flags.insert(flag) } else { flags.remove(flag) }
            events.append(KeyEvent(at: time, code: code, down: down, flags: flags, text: nil, isModifier: true, index: index))
            time += gap
        }
        while at < keys.count {
            var end = at + 1
            if keys[at].chunks {
                while end < keys.count, end - at < chunk, keys[end].chunks { end += 1 }
            }
            let needed = Set([keys[at].shift ? KeyboardKeymap.shiftCode : nil, keys[at].option ? KeyboardKeymap.optionCode : nil].compactMap { $0 })
            for code in held.subtracting(needed).sorted() { modifier(code, down: false, index: at) }
            for code in needed.subtracting(held).sorted() { modifier(code, down: true, index: at) }
            held = needed
            let text = keys[at].text == nil ? nil : keys[at..<end].compactMap(\.text).joined()
            for down in [true, false] {
                events.append(KeyEvent(at: time, code: keys[at].code, down: down, flags: flags, text: text, isModifier: false, index: at, span: end - at))
                time += gap
            }
            at = end
        }
        for code in held.sorted() { modifier(code, down: false, index: max(keys.count - 1, 0)) }
        return events
    }
}
