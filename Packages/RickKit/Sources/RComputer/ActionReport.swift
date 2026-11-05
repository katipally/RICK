import Foundation
import RChat

/// What the driver says happened, in the words the model is told to act on.
struct ActionReport: Equatable {
    enum Outcome: Equatable {
        /// The driver sent input and said how it went.
        case sent
        /// Nothing was sent.
        case refused
        /// The call failed without saying whether input went out.
        case failed
    }

    private(set) var outcome = Outcome.sent
    private(set) var effect = ""
    private(set) var route = ""
    private(set) var delivery = ""
    private(set) var verified = "unknown"
    private(set) var code: String?
    private(set) var message = ""
    private(set) var next: String?

    /// O(content blocks).
    init(_ result: JSONValue) {
        let data = result["structuredContent"]
        code = CUADesktopDriver.refusalCode(result)
        let text = result["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? ""
        let hint = data?["hint"]?.string ?? data?["error"]?["hint"]?.string
        message = hint ?? data?["refusal"]?["message"]?.string ?? (text.isEmpty ? "the driver refused the operation" : text)
        next = Self.words(data?["next_call"])
        let isRefusal = data?["effect"] == .string("refused") || data?["status"] == .string("refused") || data?["refusal"] != nil
            || (result["isError"] == .bool(true) && Self.sentNothing.contains(code ?? ""))
        if isRefusal { outcome = .refused; effect = "refused"; return }
        if result["isError"] == .bool(true) { outcome = .failed; message = text.isEmpty ? "the driver reported an error" : text; return }
        effect = data?["effect"]?.string ?? ""
        route = data?["route"]?.string ?? ""
        delivery = data?["delivery"]?["mode"]?.string ?? "unknown"
        verified = Self.verified(effect: effect, status: data?["status"]?.string)
    }

    init(failure: String) { outcome = .failed; message = failure }

    /// Confirmed is the only effect that proves itself; the others say what the driver could or could not read back.
    static func verified(effect: String, status: String?) -> String {
        switch status ?? effect {
        case "confirmed", "satisfied": "true"
        case "partial", "suspected_noop", "unsatisfied": "false"
        default: "unknown"
        }
    }

    /// Error codes the driver raises before it sends anything. Any other error may have run, such as `tool_output_invalid` with `execution_state: unknown`.
    private static let sentNothing: Set<String> = [
        "stale_element_token", "stale_bare_row", "invalid_element_token", "stale_observation", "stale_target", "window_target_not_found", "ambiguous_window_target",
        "window_id_not_found", "window_id_required", "window_minimized", "background_unavailable", "background_occluded", "foreground_unavailable", "invalid_argument",
        "invalid_arguments", "element_not_visible", "element_bounds_unavailable", "point_outside_window", "target_occluded", "target_focus_unconfirmed", "set_value_unavailable",
        "menu_path_unavailable", "px_capture_unavailable", "px_frame_mismatch", "px_window_not_found", "desktop_coordinate_scope_required", "lane_busy", "primary_target_busy",
        "permission_denied", "permission_required", "session_required", "session_not_started"
    ]

    var isStale: Bool { ["stale_element_token", "stale_bare_row", "invalid_element_token"].contains(code ?? "") }

    var wentForeground: Bool { delivery == "foreground" }

    /// The driver's `next_call` as an instruction, or nil when the only safe move is to ask the user.
    static func words(_ call: JSONValue?) -> String? {
        switch call?["tool"]?.string {
        case "get_window_state": "look again"
        case "list_windows": "call windows"
        case "launch_app": "launch the app"
        case "check_permissions": "ask the user to check Rick's permissions"
        default: nil
        }
    }

    /// `what` names the action, such as `click "Save" [s0000002a:14]`. Read operations are safe to repeat; anything that sent input is not.
    func line(_ what: String, read: Bool = false, foregroundApproved: Bool = false) -> String {
        switch outcome {
        case .refused:
            return "NOT performed: \(message.brief(300).withoutFinalPeriod). Next: \(next ?? "ask the user")."
        case .failed:
            return "Failed: \(what). \(message.brief(300)) It may have partly run. retry=unsafe. Next: look before repeating."
        case .sent:
            var line = "Done: \(what). effect=\(effect.isEmpty ? "n/a" : effect) route=\(route.isEmpty ? "n/a" : route) delivery=\(delivery.isEmpty ? "n/a" : delivery) verified=\(verified) retry=\(read ? "safe" : "unsafe")"
            if wentForeground && !foregroundApproved { line += "\nWARNING: the driver brought the app to the front without approval. Tell the user, and do not continue until they say so." }
            return line
        }
    }
}

extension String {
    var withoutFinalPeriod: String { hasSuffix(".") ? String(dropLast()) : self }
}
