import AppKit
import RChat

struct DesktopKey: Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags

    static func parse(_ text: String) throws -> DesktopKey {
        let parts = text.uppercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let key = parts.last, !key.isEmpty else { throw ChatError.invalidRequest("A key or key chord is required.") }
        var flags: CGEventFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "CMD", "COMMAND": flags.insert(.maskCommand)
            case "CTRL", "CONTROL": flags.insert(.maskControl)
            case "ALT", "OPTION": flags.insert(.maskAlternate)
            case "SHIFT": flags.insert(.maskShift)
            default: throw ChatError.invalidRequest("Unsupported key modifier: \(modifier)")
            }
        }
        let keys: [String: CGKeyCode] = [
            "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9,
            "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
            "O": 31, "U": 32, "I": 34, "P": 35, "L": 37, "J": 38, "K": 40, "N": 45, "M": 46,
            "RETURN": 36, "ENTER": 36, "TAB": 48, "SPACE": 49, "DELETE": 51, "BACKSPACE": 51,
            "ESCAPE": 53, "ESC": 53, "HOME": 115, "PAGEUP": 116, "FORWARDDELETE": 117,
            "END": 119, "PAGEDOWN": 121, "LEFT": 123, "RIGHT": 124, "DOWN": 125, "UP": 126,
            "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98,
            "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111
        ]
        guard let code = keys[key] else { throw ChatError.invalidRequest("Unsupported key. Use the type operation for literal text, or a named key/chord such as CMD+L, TAB, or RETURN.") }
        return DesktopKey(code: code, flags: flags)
    }
}
