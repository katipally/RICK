import Foundation

/// What the person is told a driver tool is doing. One verb per tool, shared by the in-app pill, the spoken progress and the cursor pill,
/// whose Rust side (Driver/crates/cua-driver-core/src/cursor_events.rs) says the same verbs in lower case: "Clicking Save", "Pressing ⌘N".
public enum DriverActivity {
    enum Verb { case click, type, press, scroll, drag, open, menu, window, raise, readWindow, readScreen, look, move, check, replay }

    static func verb(of tool: String) -> Verb? {
        switch tool {
        case "click", "double_click", "right_click": .click
        case "type_text", "set_value": .type
        case "press_key", "hotkey": .press
        case "scroll": .scroll
        case "drag": .drag
        case "launch_app": .open
        case "invoke_menu": .menu
        case "set_window_frame": .window
        case "bring_to_front": .raise
        case "get_window_state", "zoom": .readWindow
        case "get_desktop_state", "get_screen_size", "get_cursor_position": .readScreen
        case "list_apps", "list_windows": .look
        case "move_cursor": .move
        case "verify_state": .check
        case "replay_demo": .replay
        default: nil
        }
    }

    /// Longest control label, app name or menu path a line names; longer ones are cut with an ellipsis.
    static let nameLimit = 36

    private static func clipped(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : line.count > nameLimit ? String(line.prefix(nameLimit - 1)) + "…" : line
    }

    /// The line for one call: "Clicking New page in Notion", "Typing in Notion", "Pressing ⌘N", "Choosing File > Open Folder…". `app` and `element` are what the host knows of the call's app and control.
    /// `more` counts the calls a `run_steps` batch makes after the first, which names the batch.
    public static func line(_ tool: String, _ arguments: [String: JSONValue], app: String? = nil, element: String? = nil, more: Int = 0) -> String {
        let app = app.flatMap(clipped), label = element.flatMap(clipped)
        let line = switch verb(of: tool) {
        case .click?:
            switch (label, app) {
            case (let label?, let app?): String(localized: "Clicking \(label) in \(app)", bundle: .module, comment: "Status while Rick clicks a control: its name, then the app")
            case (let label?, nil): String(localized: "Clicking \(label)", bundle: .module, comment: "Status while Rick clicks a control: its name")
            case (nil, let app?): String(localized: "Clicking in \(app)", bundle: .module, comment: "Status while Rick clicks in an app")
            case (nil, nil): String(localized: "Clicking", bundle: .module, comment: "Status while Rick clicks")
            }
        case .type?:
            (app ?? label).map { String(localized: "Typing in \($0)", bundle: .module, comment: "Status while Rick types: the app or field") } ?? String(localized: "Typing", bundle: .module, comment: "Status while Rick types")
        case .press?:
            keyGlyphs(DriverToolNames.keys(tool, arguments)).map { String(localized: "Pressing \($0)", bundle: .module, comment: "Status while Rick presses a shortcut such as ⌘N") } ?? String(localized: "Pressing keys", bundle: .module, comment: "Status while Rick presses keys")
        case .scroll?:
            app.map { String(localized: "Scrolling in \($0)", bundle: .module, comment: "Status while Rick scrolls in an app") } ?? String(localized: "Scrolling", bundle: .module, comment: "Status while Rick scrolls")
        case .drag?:
            app.map { String(localized: "Dragging in \($0)", bundle: .module, comment: "Status while Rick drags in an app") } ?? String(localized: "Dragging", bundle: .module, comment: "Status while Rick drags")
        case .open?:
            app.map { String(localized: "Opening \($0)", bundle: .module, comment: "Status while Rick opens an app") } ?? String(localized: "Opening an app", bundle: .module, comment: "Status while Rick opens an app")
        case .menu?:
            (arguments["path"]?.array?.compactMap(\.string)).flatMap { clipped($0.joined(separator: " > ")) }.map { String(localized: "Choosing \($0)", bundle: .module, comment: "Status while Rick chooses a menu item: its menu path") } ?? String(localized: "Choosing a menu item", bundle: .module, comment: "Status while Rick chooses a menu item")
        case .window?: String(localized: "Moving window", bundle: .module, comment: "Status while Rick moves or resizes a window")
        case .raise?: app.map { String(localized: "Switching to \($0)", bundle: .module, comment: "Status while Rick brings an app forward") } ?? String(localized: "Switching apps", bundle: .module, comment: "Status while Rick brings an app forward")
        case .readWindow?: app.map { String(localized: "Reading \($0)", bundle: .module, comment: "Status while Rick reads an app's window") } ?? String(localized: "Reading window", bundle: .module, comment: "Status while Rick reads a window")
        case .readScreen?: String(localized: "Reading screen", bundle: .module, comment: "Status while Rick reads the screen")
        case .look?: String(localized: "Looking around", bundle: .module, comment: "Status while Rick lists apps or windows")
        case .move?: String(localized: "Moving the pointer", bundle: .module, comment: "Status while Rick moves the pointer")
        case .check?: String(localized: "Checking the result", bundle: .module, comment: "Status while Rick checks what a step did")
        case .replay?: String(localized: "Replaying a skill", bundle: .module, comment: "Status while Rick replays a recorded skill")
        case nil: tool == "run_steps" ? String(localized: "Running steps", bundle: .module, comment: "Status while Rick runs a batch of steps") : String(localized: "Using your Mac", bundle: .module, comment: "Status while Rick uses an app")
        }
        return more > 0 ? String(localized: "\(line) +\(more)", bundle: .module, comment: "Status line, then how many more steps its batch runs") : line
    }

    /// A key chord as macOS writes it: ⌃⌥⇧⌘ in that order, then the key (⌘N, ⇧⌘Z, Return, Page down). Nil when there are no keys.
    static func keyGlyphs(_ keys: [String]) -> String? {
        var held: Set<Character> = [], key: String?
        for raw in keys {
            let name = raw.trimmingCharacters(in: .whitespaces)
            switch name.lowercased() {
            case "": break
            case "ctrl", "control": held.insert("⌃")
            case "alt", "option", "opt": held.insert("⌥")
            case "shift": held.insert("⇧")
            case "cmd", "command", "meta", "super", "win", "windows": held.insert("⌘")
            default: key = name
            }
        }
        let shown = key.map { $0.count == 1 ? $0.uppercased() : $0.prefix(1).uppercased() + $0.dropFirst().replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ") } ?? ""
        let chord = "⌃⌥⇧⌘".filter(held.contains) + shown
        return chord.isEmpty ? nil : chord
    }
}
