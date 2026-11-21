import CoreGraphics
import Foundation

/// A key and the modifiers held while it goes down and up.
struct ComputerKeyChord: Equatable, Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags
    let modifiers: [ComputerModifier]
}

struct ComputerModifier: Equatable, Sendable {
    let code: CGKeyCode
    let flag: CGEventFlags
}

struct ComputerKeyError: Error, Equatable, Sendable {
    let message: String
}

/// Key names as the driver's `press_key` and `hotkey` accept them. Named keys (return, arrows, F-keys) have fixed codes. A letter, digit or symbol
/// follows the keyboard layout when one is given, and otherwise sits where it does on a US keyboard.
enum ComputerKeys {
    static func modifier(_ name: String) -> ComputerModifier? {
        switch name.lowercased() {
        case "cmd", "command", "super", "meta", "win": ComputerModifier(code: 55, flag: .maskCommand)
        case "shift": ComputerModifier(code: 56, flag: .maskShift)
        case "option", "alt": ComputerModifier(code: 58, flag: .maskAlternate)
        case "ctrl", "control": ComputerModifier(code: 59, flag: .maskControl)
        case "fn": ComputerModifier(code: 63, flag: .maskSecondaryFn)
        default: nil
        }
    }

    /// Without a layout, `+` is shift and `=`, the way a US keyboard types it. With one, a letter or symbol uses the key with the fewest modifiers and Shift or Option is
    /// added only when the layout needs it to type that character.
    static func chord(key: String, modifiers names: [String], layout: KeyboardKeymap? = nil) throws -> ComputerKeyChord {
        var held = try names.map { name in
            guard let modifier = modifier(name) else { throw ComputerKeyError(message: "Unknown modifier \"\(name)\". Use cmd, shift, option, ctrl or fn.") }
            return modifier
        }
        let plus = key == "+" || key.lowercased() == "plus"
        let folded = canonical(key)
        let single: Character? = plus ? "+" : folded.count == 1 ? folded.first : nil
        let code: CGKeyCode
        // Command and Control shortcuts on a digit follow the number row's position on every layout, so cmd+1 stays cmd+1 where the digit needs Shift (AZERTY).
        let positional = single.map { $0.isASCII && $0.isNumber } == true && held.contains { $0.flag == .maskCommand || $0.flag == .maskControl }
        if let single, !positional, let stroke = layout?.stroke(for: single) {
            code = stroke.code
            if stroke.shift { held.append(.init(code: KeyboardKeymap.shiftCode, flag: .maskShift)) }
            if stroke.option { held.append(.init(code: KeyboardKeymap.optionCode, flag: .maskAlternate)) }
        } else {
            var name = key
            if plus {
                name = "="
                held.append(.init(code: 56, flag: .maskShift))
            }
            guard let fixed = Self.code(for: name) else { throw ComputerKeyError(message: unknownKeyMessage(key)) }
            code = fixed
        }
        var seen = Set<CGKeyCode>()
        held = held.filter { seen.insert($0.code).inserted }
        return ComputerKeyChord(code: code, flags: held.reduce(into: CGEventFlags()) { $0.insert($1.flag) }, modifiers: held)
    }

    /// The last non-modifier entry is the key and every modifier entry before it is held.
    static func chord(keys: [String], layout: KeyboardKeymap? = nil) throws -> ComputerKeyChord {
        let names = keys.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let plain = names.filter { modifier($0) == nil }
        guard names.count >= 2, let key = plain.last else {
            throw ComputerKeyError(message: "hotkey.keys needs at least one modifier and one key, such as [\"cmd\", \"l\"].")
        }
        return try chord(key: key, modifiers: names.filter { modifier($0) != nil }, layout: layout)
    }

    static func code(for name: String) -> CGKeyCode? { table[canonical(name)] }

    /// Lower case with spaces, `_` and `-` dropped and common spellings folded together, so "Page_Down", "pgdn" and "ArrowLeft" all match.
    static func canonical(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard lower.count > 1 else { return lower }
        let compact = lower.filter { !" _-".contains($0) }
        return aliases[compact] ?? compact
    }

    private static let aliases: [String: String] = [
        "pgdn": "pagedown", "pgdown": "pagedown", "pgup": "pageup",
        "arrowleft": "left", "leftarrow": "left", "arrowright": "right", "rightarrow": "right",
        "arrowup": "up", "uparrow": "up", "arrowdown": "down", "downarrow": "down",
        "forwarddelete": "del", "fwddelete": "del", "deleteforward": "del", "bksp": "backspace", "kpenter": "enter", "numpadenter": "enter"
    ]

    private static let table: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "capslock": 57, "home": 115, "pageup": 116, "del": 117, "end": 119, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30,
        "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "`": 50
    ]

    /// A combination written as one key name is the common mistake, so the message says how to send it.
    static func unknownKeyMessage(_ key: String) -> String {
        guard key.count > 1, key.contains("+"), !key.hasSuffix("+") else {
            return "Unknown key name: \(key). Use a key name such as return, tab, escape, left, f5 or a single character; type printable text with type_text."
        }
        let parts = key.split(separator: "+").map(String.init)
        return "Unknown key name: \(key). A key name is one key, not a combination. Use hotkey with keys: \(parts.map { "\"\($0.lowercased())\"" }.joined(separator: ", "))."
    }

    /// Return and keypad Enter carry their character as well as their code: Chromium's address bar submits on the character.
    static let enterCharacters: [CGKeyCode: String] = [36: "\r", 76: "\u{3}"]

    /// Return and Tab in typed text are real key presses: as a Unicode payload on the A key they do nothing in an omnibox or a name box.
    static func controlKey(for character: Character) -> CGKeyCode? {
        switch character {
        case "\n", "\r", "\r\n": 36
        case "\t": 48
        default: nil
        }
    }
}
