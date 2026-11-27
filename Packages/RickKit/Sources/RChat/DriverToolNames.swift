import Foundation
import FoundationModels

/// A tool that acts on or reads the screen through the embedded driver, so the loop can tell it from every other tool.
public protocol ScreenCall: Tool {}

/// The driver tools Rick exposes, by what they do. Names are the driver's own, except `replay_demo`, which Rick owns; the snapshot in RComputer holds the driver's schemas.
/// Left out on purpose, because the host owns sessions and the cursor: start_session, end_session, list_sessions, get_session, get_agent_cursor_state, set_agent_cursor_enabled, set_agent_cursor_motion, set_agent_cursor_theme.
/// Also left out: kill_app, set_config and get_accessibility_tree (deprecated).
/// Left out because Rick has its own: clipboard_read and clipboard_write (the clipboard tool).
/// Left out because only Rick's diagnostics need them, through the host: check_permissions, health_report and get_config.
public enum DriverToolNames {
    public static let observation: Set<String> = [
        "get_window_state", "list_apps", "list_windows", "zoom", "get_screen_size", "get_cursor_position", "verify_state", "get_desktop_state",
    ]

    public static let acting: Set<String> = [
        "launch_app", "bring_to_front", "set_window_frame", "invoke_menu", "click", "double_click", "right_click", "drag", "type_text", "press_key",
        "hotkey", "set_value", "scroll", "move_cursor", "run_steps", "replay_demo",
    ]

    public static let all = observation.union(acting)

    /// Codes a driver result carries that name a limit the call met and still worked within: set_window_frame held the size to the app's own bound. They are no refusal.
    public static let clamped: Set<String> = ["min_size_enforced", "max_size_enforced"]

    /// What a turn offers up front; the rest stays behind tool search.
    public static let core: Set<String> = [
        "list_apps", "launch_app", "list_windows", "get_window_state", "click", "type_text", "press_key", "hotkey", "scroll", "set_value", "run_steps",
    ]
}

extension DriverToolNames {
    /// Key names the driver runs as a press_key of that key when a step names one as its tool (`{"tool": "return"}`), unless the step gives its own `key`.
    static let keySteps: Set = ["return", "enter", "tab", "escape", "esc", "space", "backspace", "up", "down", "left", "right", "home", "end", "pageup", "pagedown"]
    /// Other step names the driver runs as a tool of its own (batch_tools.rs `TOOL_ALIASES` and `rewrite_step`).
    static let stepAliases = ["press": "press_key", "key": "press_key", "keypress": "press_key", "type": "type_text", "set": "set_value", "hover": "move_cursor", "mouse_move": "move_cursor",
                                      "triple_click": "click"]
    /// Fields that make a `press` step with no `key` a press of that element, which the driver runs as a click (batch_tools.rs `parse_action`).
    private static let pressTargets = ["element_token", "element_index", "role", "name", "label", "x"]
    private static let stepFields: Set = ["tool", "args", "wait_for", "expect", "timeout_ms"]

    /// One step of a `run_steps` call, whichever of the three forms the model wrote ({tool, args}, {tool, fields beside it} or {<tool>: args}): the name as written, the tool it runs as, and its own arguments.
    /// The {<tool>: args} form is named by its one other field, as the driver reads it, so an alias step such as `{"return": {}}` is a call too. Nil for a step that is only a wait or a check.
    public static func step(_ raw: JSONValue) -> (name: String, tool: String, args: [String: JSONValue])? {
        guard let step = raw.object, let name = step["tool"]?.string ?? step.first(where: { !stepFields.contains($0.key) && $0.value != .null })?.key else { return nil }
        // A flat step's null or empty fields say nothing to the driver (`parse_step`), so `{"tool": "press", "key": null, "element_token": ...}` is a click there and here.
        let args = step["args"]?.object ?? step[name]?.object ?? step.filter { !stepFields.contains($0.key) && $0.value != .null && $0.value != .object([:]) }
        let pressed = name == "press" && args["key"] == nil && pressTargets.contains { args[$0] != nil }
        return (name, pressed ? "click" : keySteps.contains(name) ? "press_key" : stepAliases[name] ?? name, args)
    }

    /// The calls one tool call makes: itself, or for `run_steps` each of its steps. A step that names no window takes the batch's `pid`, `window_id`, `app` and `window`. A step that is only a wait or a check makes no call.
    public static func calls(_ tool: String, _ arguments: JSONValue) -> [(tool: String, arguments: [String: JSONValue])] {
        guard tool == "run_steps" else { return [(tool, arguments.object ?? [:])] }
        let shared = ["pid", "window_id", "app", "window"].compactMap { key in arguments[key].map { (key, $0) } }
        return (arguments["steps"]?.array ?? []).compactMap(step).map { step in
            let key: [String: JSONValue] = keySteps.contains(step.name) && step.args["key"] == nil ? ["key": .string(step.name)] : [:]
            var args = Dictionary(uniqueKeysWithValues: shared).merging(step.args) { $1 }.merging(key) { $1 }
            // A step's hotkey of one key runs as a press_key of it (`rewrite_step`), which presses only the modifiers it knows, so `["hyper+return"]` is a Return.
            guard step.tool == "hotkey", let keys = args["keys"]?.array, keys.count == 1, let only = keys[0].string else { return (tool: step.tool, arguments: args) }
            args["keys"] = nil
            args["key"] = .string(only)
            return (tool: "press_key", arguments: args)
        }
    }

    /// The keys a press_key or hotkey call sends, modifiers first. A batch step's hotkey may give `keys` as one string, which the driver presses as a single key.
    static func keys(_ tool: String, _ arguments: [String: JSONValue]) -> [String] {
        guard tool == "hotkey" else { return (arguments["modifiers"]?.array?.compactMap(\.string) ?? []) + [arguments["key"]?.string].compactMap { $0 } }
        return arguments["keys"]?.array?.compactMap(\.string) ?? arguments["keys"]?.string.map { $0.split(separator: "+").map(String.init) } ?? []
    }

    /// The keys a press_key or hotkey call sends, as `cmd+shift+v`.
    public static func chord(_ tool: String, _ arguments: [String: JSONValue]) -> String { keys(tool, arguments).joined(separator: "+") }
}

extension DriverToolNames {
    private static let navigableSchemes: Set<String> = ["http", "https", "file", "x-apple.systempreferences"]

    /// Whether a call changes what is on screen and nothing the person stored: raising a window, scrolling, or launching an app only to open a web, file or Settings address. A click, key or menu choice cannot be told from an edit by its arguments, so none of them is.
    public static func navigates(_ tool: String, _ arguments: [String: JSONValue]) -> Bool {
        switch tool {
        case "launch_app": (arguments["additional_arguments"]?.array ?? []).isEmpty && (arguments["urls"]?.array ?? []).allSatisfy { navigableSchemes.contains(URL(string: $0.string ?? "")?.scheme?.lowercased() ?? "file") }
        case "bring_to_front", "scroll": true
        default: false
        }
    }
}
