import Foundation
import FoundationModels

/// A tool that acts on or reads the screen through the embedded driver, so the loop can tell it from every other tool.
public protocol ScreenCall: Tool {}

/// The driver tools Rick exposes, by what they do. Names are the driver's own, except `replay_demo`, which Rick owns; the snapshot in RComputer holds the driver's schemas.
/// Left out on purpose, because the host owns sessions and the cursor: start_session, end_session, list_sessions, get_session, get_agent_cursor_state, set_agent_cursor_enabled, set_agent_cursor_motion, set_agent_cursor_theme.
/// Also left out: kill_app, install_extension, install_ffmpeg, parse_visual_regions, replay_trajectory, run_script, set_config, start_recording, stop_recording, get_recording_state and get_accessibility_tree (deprecated).
/// Left out because Rick has its own: every browser_* tool, page and get_browser_state (the browse tool and the extension are the one browser path), get_guide (the skills are the guidance), and clipboard_read and clipboard_write (the clipboard tool).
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
    /// Names the driver maps onto press_key or type_text inside a batch.
    private static let keyAliases: Set = ["press", "key", "keypress", "return", "enter", "tab", "escape", "esc", "space", "backspace", "up", "down", "left", "right", "home", "end", "pageup", "pagedown"]

    /// One step of a `run_steps` call, whichever of the three forms the model wrote ({tool, args}, {tool, fields beside it} or {<tool>: args}): the name as written, the tool it runs as, and its own arguments.
    /// Nil for a step that is only a wait or a check.
    public static func step(_ raw: JSONValue) -> (name: String, tool: String, args: [String: JSONValue])? {
        guard let step = raw.object, let name = step["tool"]?.string ?? step.keys.first(where: all.contains) else { return nil }
        let args = step["args"]?.object ?? step[name]?.object ?? step.filter { !["tool", "wait_for", "expect", "timeout_ms"].contains($0.key) }
        return (name, keyAliases.contains(name) ? "press_key" : name == "type" ? "type_text" : name, args)
    }

    /// The calls one tool call makes: itself, or for `run_steps` each of its steps. A step that names no window takes the batch's `pid`, `window_id`, `app` and `window`. A step that is only a wait or a check makes no call.
    public static func calls(_ tool: String, _ arguments: JSONValue) -> [(tool: String, arguments: [String: JSONValue])] {
        guard tool == "run_steps" else { return [(tool, arguments.object ?? [:])] }
        let shared = ["pid", "window_id", "app", "window"].compactMap { key in arguments[key].map { (key, $0) } }
        return (arguments["steps"]?.array ?? []).compactMap(step).map { (tool: $0.tool, arguments: Dictionary(uniqueKeysWithValues: shared).merging($0.args) { $1 }) }
    }

    /// The keys a press_key or hotkey call sends, modifiers first.
    static func keys(_ tool: String, _ arguments: [String: JSONValue]) -> [String] {
        tool == "hotkey" ? arguments["keys"]?.array?.compactMap(\.string) ?? [] : (arguments["modifiers"]?.array?.compactMap(\.string) ?? []) + [arguments["key"]?.string].compactMap { $0 }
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
