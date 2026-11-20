import Foundation
import FoundationModels

/// A tool that acts on or reads the screen through the embedded driver, so the loop can tell it from every other tool.
public protocol ScreenCall: Tool {}

/// The cua-driver tools Rick exposes, by what they do. Names are the driver's own; the snapshot in RComputer holds their schemas.
/// Left out on purpose: kill_app, install_extension, install_ffmpeg, parse_visual_regions, replay_trajectory, run_script, set_config, start_recording, stop_recording,
/// check_for_update, and get_accessibility_tree (deprecated).
public enum CuaToolNames {
    public static let observation: Set<String> = [
        "get_window_state", "list_apps", "list_windows", "zoom", "get_screen_size", "get_cursor_position", "verify_state", "check_permissions",
        "health_report", "get_agent_cursor_state", "list_sessions", "get_session", "get_desktop_state", "get_browser_state", "clipboard_read",
        "get_config", "get_guide", "get_recording_state",
    ]

    public static let acting: Set<String> = [
        "launch_app", "bring_to_front", "set_window_frame", "invoke_menu", "click", "double_click", "right_click", "drag", "type_text", "press_key",
        "hotkey", "set_value", "scroll", "move_cursor", "clipboard_write", "run_steps", "page", "browser_prepare", "browser_navigate", "browser_motion_policy",
        "browser_click", "browser_type", "browser_select", "browser_dialog", "browser_set_input_files", "browser_download", "browser_pointer",
        "start_session", "end_session", "set_agent_cursor_enabled", "set_agent_cursor_motion", "set_agent_cursor_theme",
    ]

    public static let all = observation.union(acting)

    /// What a turn offers up front; the rest stays behind tool search.
    public static let core: Set<String> = [
        "list_apps", "launch_app", "list_windows", "get_window_state", "click", "type_text", "press_key", "hotkey", "scroll", "set_value", "run_steps",
    ]

    /// A worker drives apps and reads, but does not run Rick's own session or cursor setup, write the clipboard, or move files in and out of a browser.
    public static let workerAllowed = all.subtracting([
        "start_session", "end_session", "set_agent_cursor_enabled", "set_agent_cursor_motion", "set_agent_cursor_theme",
        "clipboard_write", "browser_download", "browser_set_input_files",
    ])
}
