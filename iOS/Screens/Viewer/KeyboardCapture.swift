import RLink
import SwiftUI
import UIKit

/// A zero-size first responder: typed characters and hardware key presses become `KeyInput`. While `active` it holds the keyboard focus, so a hardware keyboard works at once;
/// `softKeyboard` decides whether the on-screen one shows too, and `secure` keeps it from learning or suggesting what is typed, as for a password.
struct KeyboardCapture: UIViewRepresentable {
    let active: Bool
    let softKeyboard: Bool
    let secure: Bool
    let send: (_ input: KeyInput, _ repeating: Bool) -> Void

    func makeUIView(context: Context) -> Capture { Capture() }

    func updateUIView(_ view: Capture, context: Context) {
        view.send = send
        view.isSecureTextEntry = secure
        view.softKeyboard = softKeyboard
        view.active = active
    }

    final class Capture: UIView, UIKeyInput {
        var send: (KeyInput, Bool) -> Void = { _, _ in }
        var active = false { didSet { focus() } }
        var softKeyboard = false { didSet { if isFirstResponder { reloadInputViews() } } }
        var isSecureTextEntry = false { didSet { if isSecureTextEntry != oldValue, isFirstResponder { reloadInputViews() } } }

        var autocorrectionType = UITextAutocorrectionType.no
        var spellCheckingType = UITextSpellCheckingType.no
        var smartQuotesType = UITextSmartQuotesType.no
        var smartDashesType = UITextSmartDashesType.no
        var smartInsertDeleteType = UITextSmartInsertDeleteType.no
        var autocapitalizationType = UITextAutocapitalizationType.none

        private let noKeyboard = UIView()
        private var repeating: (code: UIKeyboardHIDUsage, task: Task<Void, Never>)?

        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }

        override var inputView: UIView? { softKeyboard ? nil : noKeyboard }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focus()
        }

        private func focus() {
            guard window != nil else { return }
            if active { becomeFirstResponder() } else { _ = resignFirstResponder() }
        }

        func insertText(_ text: String) {
            send(text == "\n" ? KeyInput(key: .returnKey) : KeyInput(text: text), false)
        }

        func deleteBackward() { send(KeyInput(key: .delete), false) }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var rest = presses
            for press in presses {
                guard let key = press.key, let input = Self.input(for: key) else { continue }
                send(input, false)
                if Self.repeatable.contains(key.keyCode) { startRepeat(key.keyCode, input) }
                rest.remove(press)
            }
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            release(presses)
            super.pressesEnded(presses, with: event)
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            release(presses)
            super.pressesCancelled(presses, with: event)
        }

        override func resignFirstResponder() -> Bool {
            stopRepeat()
            return super.resignFirstResponder()
        }

        private func startRepeat(_ code: UIKeyboardHIDUsage, _ input: KeyInput) {
            stopRepeat()
            repeating = (code, Task { [weak self] in
                try? await Task.sleep(for: KeyRepeat.delay)
                while !Task.isCancelled {
                    self?.send(input, true)
                    try? await Task.sleep(for: KeyRepeat.interval)
                }
            })
        }

        private func release(_ presses: Set<UIPress>) {
            if let code = repeating?.code, presses.contains(where: { $0.key?.keyCode == code }) { stopRepeat() }
        }

        private func stopRepeat() {
            repeating?.task.cancel()
            repeating = nil
        }

        private static let repeatable: Set<UIKeyboardHIDUsage> = [
            .keyboardDeleteOrBackspace, .keyboardDeleteForward, .keyboardLeftArrow, .keyboardRightArrow, .keyboardUpArrow, .keyboardDownArrow,
        ]

        private static let special: [UIKeyboardHIDUsage: SpecialKey] = [
            .keyboardReturnOrEnter: .returnKey, .keyboardEscape: .escape, .keyboardTab: .tab,
            .keyboardDeleteOrBackspace: .delete, .keyboardDeleteForward: .forwardDelete,
            .keyboardLeftArrow: .left, .keyboardRightArrow: .right, .keyboardUpArrow: .up, .keyboardDownArrow: .down,
            .keyboardHome: .home, .keyboardEnd: .end, .keyboardPageUp: .pageUp, .keyboardPageDown: .pageDown,
        ]

        /// Special keys always, and any character held with Command, Option or Control. Plain characters return nil and arrive through `insertText`.
        private static func input(for key: UIKey) -> KeyInput? {
            let flags = key.modifierFlags
            let pairs: [(UIKeyModifierFlags, KeyModifier)] = [(.command, .command), (.alternate, .option), (.control, .control), (.shift, .shift)]
            let modifiers = pairs.filter { flags.contains($0.0) }.map(\.1)
            if let special = special[key.keyCode] { return KeyInput(key: special, modifiers: modifiers) }
            guard !flags.isDisjoint(with: [.command, .alternate, .control]), !key.charactersIgnoringModifiers.isEmpty else { return nil }
            return KeyInput(text: key.charactersIgnoringModifiers, modifiers: modifiers)
        }
    }
}
