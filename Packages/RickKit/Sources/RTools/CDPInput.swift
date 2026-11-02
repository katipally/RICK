import Foundation
import RChat

/// Sends one `PageInput` to a tab over an open CDP connection. The connection belongs to a browser Rick launched; this type cannot open one.
/// Everything is page-level (`Input.*`), so the window is never raised and the pointer never moves.
struct CDPInput: Sendable {
    let connection: CDPConnection
    let tab: String
    let session: String

    /// Page position of a window point, or nil on the browser's own toolbar or outside the page. The browser reports the window and the page
    /// viewport separately, so their difference is the toolbar; the page cannot influence either number.
    private func page(_ x: Double, _ y: Double) async throws -> (x: Double, y: Double)? {
        let window = try await connection.send("Browser.getWindowForTarget", ["targetId": tab])["bounds"]
        let metrics = try await connection.send("Page.getLayoutMetrics", session: session)
        guard let width = window?["width"]?.double, let height = window?["height"]?.double,
              let viewport = metrics["cssVisualViewport"] ?? metrics["visualViewport"],
              let innerWidth = viewport["clientWidth"]?.double, let innerHeight = viewport["clientHeight"]?.double else { return nil }
        let point = (x: x - max(width - innerWidth, 0) / 2, y: y - max(height - innerHeight, 0))
        return point.x >= 0 && point.y >= 0 && point.x < innerWidth && point.y < innerHeight ? point : nil
    }

    func deliver(_ input: PageInput) async throws -> PageInputOutcome {
        switch input {
        case .click(let x, let y, let right, let count):
            guard let at = try await page(x, y) else { return .skipped(Self.offPage) }
            try await click(at, right: right, count: count)
        case .scroll(let x, let y, let deltaY):
            guard let at = try await page(x, y) else { return .skipped(Self.offPage) }
            _ = try await mouse("mouseWheel", at, extra: ["deltaX": 0, "deltaY": deltaY])
        case .type(let text, let x, let y):
            if let x, let y {
                guard let at = try await page(x, y) else { return .skipped(Self.offPage) }
                try await click(at, right: false, count: 1)
            }
            _ = try await connection.send("Input.insertText", ["text": text], session: session)
        case .key(let name, let modifiers):
            guard let key = Self.key(named: name) else { return .skipped("\(name) is not a key the page input can send.") }
            let bits = modifiers.reduce(0) { $0 | (Self.modifierBits[$1] ?? 0) }
            // A key with text produces the character; a chord with ctrl or alt is a shortcut and carries none.
            let text = bits & 3 == 0 ? key.text : nil
            for type in ["keyDown", "keyUp"] {
                var params: [String: any Sendable] = ["type": type, "key": key.key, "code": key.code, "windowsVirtualKeyCode": key.code, "modifiers": bits]
                if type == "keyDown", let text { params["text"] = text }
                _ = try await connection.send("Input.dispatchKeyEvent", params, session: session)
            }
        }
        return .delivered
    }

    private static let offPage = "The point is on the browser's own toolbar or outside the page."
    private static let modifierBits = ["alt": 1, "ctrl": 2, "shift": 8]

    private func mouse(_ type: String, _ at: (x: Double, y: Double), button: String = "none", count: Int = 0, extra: [String: any Sendable] = [:]) async throws -> JSONValue {
        var params: [String: any Sendable] = ["type": type, "x": at.x, "y": at.y, "button": button, "clickCount": count]
        for (name, value) in extra { params[name] = value }
        return try await connection.send("Input.dispatchMouseEvent", params, session: session)
    }

    private func click(_ at: (x: Double, y: Double), right: Bool, count: Int) async throws {
        let button = right ? "right" : "left"
        _ = try await mouse("mouseMoved", at)
        for number in 1...max(count, 1) {
            _ = try await mouse("mousePressed", at, button: button, count: number)
            _ = try await mouse("mouseReleased", at, button: button, count: number)
        }
    }

    /// The DOM key, the key code and the text a press types, for a name the desktop tool uses. One printable character is itself.
    private static func key(named name: String) -> (key: String, code: Int, text: String?)? {
        let named: [String: (String, Int, String?)] = [
            "return": ("Enter", 13, "\r"), "enter": ("Enter", 13, "\r"), "tab": ("Tab", 9, nil), "space": (" ", 32, " "),
            "delete": ("Backspace", 8, nil), "backspace": ("Backspace", 8, nil), "forwarddelete": ("Delete", 46, nil),
            "escape": ("Escape", 27, nil), "esc": ("Escape", 27, nil), "home": ("Home", 36, nil), "end": ("End", 35, nil),
            "pageup": ("PageUp", 33, nil), "pagedown": ("PageDown", 34, nil),
            "left": ("ArrowLeft", 37, nil), "up": ("ArrowUp", 38, nil), "right": ("ArrowRight", 39, nil), "down": ("ArrowDown", 40, nil)
        ]
        if let found = named[name.lowercased()] { return found }
        guard name.count == 1, let scalar = name.unicodeScalars.first, scalar.isASCII else { return nil }
        return (name, Int(name.uppercased().unicodeScalars.first!.value), name)
    }
}
