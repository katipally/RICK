import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// The key, and the Shift and Option held with it, that types one character on a layout.
struct KeyStroke: Equatable, Sendable {
    var code: CGKeyCode
    var shift = false
    var option = false
}

/// Character to key for one keyboard layout, so typing and shortcuts hit the keys the layout puts those characters on (Dvorak, AZERTY, ...).
struct KeyboardKeymap: Sendable {
    static let shiftCode: CGKeyCode = 56
    static let optionCode: CGKeyCode = 58
    /// The number pad types digits and signs the main block also types; those keys are left out so a character always maps to the main block.
    private static let keypad: Set<CGKeyCode> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
    private static let combos: [(shift: Bool, option: Bool)] = [(false, false), (true, false), (false, true), (true, true)]

    private let strokes: [Character: KeyStroke]

    var count: Int { strokes.count }

    /// `translate(code, shift, option)` is what the layout types for a key, or nil. Fewest modifiers win, then the lowest key code.
    /// O(4 x 128) translations once, O(1) per lookup.
    init(translate: (CGKeyCode, Bool, Bool) -> String?) {
        var strokes: [Character: KeyStroke] = [:]
        for combo in Self.combos {
            for code in CGKeyCode(0)..<128 where !Self.keypad.contains(code) {
                guard let typed = translate(code, combo.shift, combo.option), typed.count == 1, let character = typed.first,
                      !character.isNewline, character.asciiValue.map({ $0 >= 32 && $0 != 127 }) ?? true, strokes[character] == nil else { continue }
                strokes[character] = KeyStroke(code: code, shift: combo.shift, option: combo.option)
            }
        }
        self.strokes = strokes
    }

    func stroke(for character: Character) -> KeyStroke? { strokes[character] }
}

/// The layouts the machine has, read on the main actor because Text Services is not thread safe.
protocol KeyboardLayoutProvider: Sendable {
    /// The layout being typed on, or with `ascii` the Latin one Command shortcuts follow when it is not Latin. Nil when the system gives none.
    func keymap(ascii: Bool) async -> KeyboardKeymap?
}

struct SystemKeyboardLayouts: KeyboardLayoutProvider {
    func keymap(ascii: Bool) async -> KeyboardKeymap? { await MainActor.run { LayoutCache.keymap(ascii: ascii) } }
}

/// Keymaps by input source id, so a layout is read once and a switch of layout reads the new one.
@MainActor private enum LayoutCache {
    private static var maps: [String: KeyboardKeymap] = [:]

    static func keymap(ascii: Bool) -> KeyboardKeymap? {
        for source in [ascii ? nil : TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()].compactMap({ $0 }) {
            guard let idPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
                  let dataPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(idPointer).takeUnretainedValue() as String
            if let known = maps[id] { return known }
            // The layout data belongs to the input source, so the source must outlive the reads.
            let built = withExtendedLifetime(source) { build(Unmanaged<CFData>.fromOpaque(dataPointer).takeUnretainedValue()) }
            maps[id] = built
            return built
        }
        return nil
    }

    private static func build(_ data: CFData) -> KeyboardKeymap {
        let layout = UnsafeRawPointer(CFDataGetBytePtr(data)).assumingMemoryBound(to: UCKeyboardLayout.self)
        return KeyboardKeymap { code, shift, option in
            // UCKeyTranslate takes Carbon modifier bits shifted right by 8: Shift 2, Option 8.
            let modifiers = UInt32((shift ? 2 : 0) | (option ? 8 : 0))
            var dead: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            // A key that starts a dead-key sequence (´ ¨ ^ ~ on US-International or AZERTY) would compose with the next character, so it is left unmapped
            // and that character goes out as a Unicode payload instead.
            guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()), 0,
                                 &dead, characters.count, &length, &characters) == noErr, dead == 0, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }
}
