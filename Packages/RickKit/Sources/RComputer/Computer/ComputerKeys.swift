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

/// The keys Rick presses itself, as opposed to the ones the driver presses for the model.
enum ComputerKeys {
    static let command = ComputerModifier(code: 55, flag: .maskCommand)
    static let rightArrow: CGKeyCode = 124

    /// Where a US keyboard puts the letters of the shortcuts Rick sends, for when no layout can be read.
    private static let usLetters: [Character: CGKeyCode] = ["a": 0, "v": 9]

    /// Command plus a letter, on the key the layout puts that letter on, with Shift or Option added only when the layout needs it. Nil for a
    /// letter that neither the layout nor the US fallback places.
    static func command(_ key: Character, layout: KeyboardKeymap?) -> ComputerKeyChord? {
        var held = [command]
        let code: CGKeyCode
        if let stroke = layout?.stroke(for: key) {
            code = stroke.code
            if stroke.shift { held.append(.init(code: KeyboardKeymap.shiftCode, flag: .maskShift)) }
            if stroke.option { held.append(.init(code: KeyboardKeymap.optionCode, flag: .maskAlternate)) }
        } else if let fixed = usLetters[key] {
            code = fixed
        } else {
            return nil
        }
        return ComputerKeyChord(code: code, flags: held.reduce(into: CGEventFlags()) { $0.insert($1.flag) }, modifiers: held)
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
