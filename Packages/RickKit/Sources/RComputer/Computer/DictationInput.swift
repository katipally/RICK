import AppKit
import CoreGraphics
import Foundation

/// Borrows the pasteboard for one paste and gives it back whole, unless something else was copied in the meantime.
struct BorrowedPaste {
    static let settle = Duration.milliseconds(500)
    let clipboard: any ClipboardHost

    /// Runs `press` with `text` on the pasteboard, marked transient and concealed so clipboard managers skip it.
    /// False, with the pasteboard untouched, when what it holds cannot be read back whole.
    func run(_ text: String, settle: Duration = Self.settle, press: () async throws -> Void) async throws -> Bool {
        guard let saved = clipboard.contents() else { return false }
        let mark = clipboard.write([["public.utf8-plain-text": Data(text.utf8), "org.nspasteboard.TransientType": Data(), "org.nspasteboard.ConcealedType": Data()]])
        defer { if clipboard.changeCount == mark { _ = clipboard.write(saved) } }
        try await press()
        try await Task.sleep(for: settle)
        return true
    }
}

/// Puts dictated text into the app in front with the real keyboard. Both routes stop at once if `pid` leaves the front.
public enum DictationInput {
    public struct Refused: Error { public let reason: String }
    /// At human speed 4,000 characters would hold the keyboard for minutes.
    static let typingBase = 0.012
    static let typingChunk = 8
    static let maxTypedCharacters = 4_000

    /// Command-V. Returns false when the pasteboard could not be borrowed, so the caller can type instead.
    public static func paste(_ text: String, into pid: pid_t) async throws -> Bool {
        let layout = await SystemKeyboardLayouts().keymap(ascii: true)
        let chord = try ComputerKeys.chord(keys: ["cmd", "v"], layout: layout)
        return try await BorrowedPaste(clipboard: SystemClipboard()).run(text) {
            try requireFront(pid)
            for modifier in chord.modifiers { post(modifier.code, down: true, flags: chord.flags) }
            defer {
                post(chord.code, down: false, flags: chord.flags)
                for modifier in chord.modifiers.reversed() { post(modifier.code, down: false, flags: []) }
            }
            post(chord.code, down: true, flags: chord.flags)
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    /// Types `text` as Unicode payloads at a fast human rhythm. Line breaks become spaces: dictation never presses Return.
    public static func type(_ text: String, into pid: pid_t) async throws {
        let flat = text.map { $0.isNewline ? " " : String($0) }.joined()
        guard flat.count <= maxTypedCharacters else { throw Refused(reason: "Too long to type") }
        let keys = flat.map { TypedKey.resolve($0, keymap: nil) }
        let origin = ContinuousClock.now
        var checked = -1
        for event in HumanTyping.plan(keys, seed: .random(in: .min ... .max), base: typingBase) {
            if event.index - checked >= typingChunk { checked = event.index; try requireFront(pid) }
            try await Task.sleep(until: origin + .seconds(event.at))
            post(event.code, down: event.down, flags: event.flags, text: event.text)
        }
    }

    private static func requireFront(_ pid: pid_t) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw Refused(reason: "The app lost the front") }
    }

    private static let host = SystemRealPointerHost()

    private static func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, text: String? = nil) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        if let text { let units = Array(text.utf16); event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
        host.post(event)
    }
}
