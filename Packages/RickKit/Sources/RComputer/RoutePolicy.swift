import Foundation
import RHome

/// The one route computer use takes, chosen here and never by the model. Rick takes the user's mouse and keyboard and acts at once, with no wait for them to be idle:
///
///     click, type, press_key, hotkey, scroll, drag, hover   real HID input: the app and window come to the front (activated, raised, unminimized, its Space shown),
///                                                           the pointer moves there and clicks, text goes in as Unicode key events and chords as key codes
///     set_value, menu (by path), window, select all,
///     slider step, right click on an element                accessibility: instant and read back, with no gesture and no front app
///
/// If the user moves the mouse or types while a gesture runs, it stops with `user_took_over` and releases every key and button. Nothing is handed back afterwards: the pointer and the
/// front stay where the task left them. A sensitive app asks every time, and so does any app while "Let Rick control apps" is off.
enum RoutePolicy {
    /// Whether an action sends real input, which takes the whole desktop, or is done through accessibility. A `menu` takes the real keyboard only for the shortcut it was given.
    static func takesRealInput(_ operation: ComputerOperation, hasShortcut: Bool = false) -> Bool {
        switch operation {
        case .click, .type, .press_key, .hotkey, .scroll, .drag, .hover: true
        case .menu: hasShortcut
        default: false
        }
    }

    /// Returns when Rick may take the real input for an app: at once, or after the user answers `ask`. Throws what `ask` throws for a declined prompt. O(1).
    @MainActor static func admit(_ permission: Permission, ask: () async throws -> Void) async throws {
        if permission == .ask { try await ask() }
    }

    /// With "Let Rick control apps" on an app is `always`, except a sensitive one, which is `ask` every time.
    enum Permission: Sendable, Equatable { case always, ask }
}
