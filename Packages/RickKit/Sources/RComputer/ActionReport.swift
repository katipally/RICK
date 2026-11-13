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
    /// Set when a long text went in as one paste through the clipboard instead of key by key.
    private(set) var pasted = false
    private(set) var verified = "unknown"
    private(set) var code: String?
    private(set) var message = ""
    private(set) var next: String?
    /// Set when typing was cut short after some characters went out, so the text is partly in the field.
    private(set) var partial: String?
    /// The titles of a menu the driver listed instead of pressing.
    private(set) var menuItems: [String]?
    /// Set when an accessibility act pulled the app forward and the driver sent it back.
    private(set) var focusChanged = false

    /// O(content blocks).
    init(_ result: JSONValue) {
        let data = result["structuredContent"]
        code = DriverReplies.refusalCode(result)
        let text = result["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? ""
        let hint = data?["hint"]?.string ?? data?["error"]?["hint"]?.string
        message = Self.inToolWords(hint ?? data?["refusal"]?["message"]?.string ?? (text.isEmpty ? "the driver refused the operation" : text))
        next = Self.words(data?["next_call"])
        menuItems = data?["menu_items"]?.array?.compactMap(\.string)
        focusChanged = data?["focus_changed"] == .bool(true)
        let isRefusal = data?["effect"] == .string("refused") || data?["status"] == .string("refused") || data?["refusal"] != nil
            || (result["isError"] == .bool(true) && Self.sentNothing.contains(code ?? ""))
        if isRefusal {
            let delivered = data?["delivered_chars"]?.integer ?? 0
            guard delivered > 0 else { outcome = .refused; effect = "refused"; return }
            let cause = data?["reason"]?.string == "user_took_over" ? "the user took over" : "the app lost the front"
            let total = data?["requested_chars"]?.integer.flatMap { $0 >= delivered ? $0 : nil }
            outcome = .failed; effect = "partial"
            partial = "Partially typed \(delivered)\(total.map { " of \($0)" } ?? "") characters before \(cause) (delivered_chars=\(delivered))"
            return
        }
        if result["isError"] == .bool(true) { outcome = .failed; message = text.isEmpty ? "the driver reported an error" : Self.inToolWords(text); return }
        effect = data?["effect"]?.string ?? ""
        route = data?["route"]?.string ?? ""
        delivery = data?["delivery"]?["mode"]?.string ?? "unknown"
        pasted = data?["pasted"] == .bool(true)
        verified = Self.verified(effect: effect, status: data?["status"]?.string)
    }

    init(failure: String) { outcome = .failed; message = failure }

    /// What an input says when neither the driver nor the window showed any change. It does not say the input failed: a change can be off screen.
    static let noVisibleChange = "no_visible_change"

    /// An input the driver sent but could not read back is judged by the window afterwards, its tree and its pixels: `changed` says something moved, not that the
    /// input did it, and `no_visible_change` says neither moved. Nil, an unreadable window, leaves it unverifiable.
    mutating func observe(moved: Bool?) {
        guard outcome == .sent, effect == "unverifiable", let moved else { return }
        effect = moved ? "changed" : Self.noVisibleChange
        verified = Self.verified(effect: effect, status: nil)
    }

    /// A click or press on one of these may only have moved something near it, so a change after it does not show the page handled it.
    static let inertRoles: Set<String> = ["AXStaticText", "AXGroup", "AXImage", "AXUnknown"]

    /// A change after input aimed at text, a group or an image is weak evidence, since a page rarely listens on those: it is reported as `unconfirmed`, with where to go next.
    /// Returns the hint, or nil when the role is a real control or the driver already confirmed the effect.
    mutating func doubt(role: String) -> String? {
        guard outcome == .sent, Self.inertRoles.contains(role), effect != "confirmed" else { return nil }
        if effect == "changed" { effect = "unconfirmed" }
        let kind = role.dropFirst(2).lowercased()
        return "Weak evidence: a \(kind) row is not a control, so the app may not have handled this. Check the result with look or verify; if it did not happen, click the button or link that contains it (its parent row) or its pixels."
    }

    /// The effect as the model reads it: verified (the window or a read-back shows it), suspected_noop (sent, nothing moved), unverified (sent, cannot be judged) or refused.
    var label: String {
        switch outcome {
        case .refused: "refused"
        case .failed: "unverified"
        case .sent:
            switch verified == "true" ? "confirmed" : effect {
            case "confirmed", "changed": "verified"
            case "none", Self.noVisibleChange, "suspected_noop", "unsatisfied": "suspected_noop"
            case "refused": "refused"
            default: "unverified"
            }
        }
    }

    /// The driver's own tool names in the words of the `computer` tool, the only vocabulary the model has.
    private static let toolWords: [(driver: String, tool: String)] = [
        ("get_window_state", "look"), ("list_windows", "windows"), ("capture_id", "screenshot"), ("element_token", "token"), ("window_id", "window"),
        ("max_elements", "amount"), ("delivery_mode", "foreground"), ("set_value", "set"), ("type_text", "type"), ("press_key", "key"), ("invoke_menu", "menu"),
        ("verify_state", "verify"), ("launch_app", "launch"), ("app_control in settings.json", "\"\(ComputerPointerSetting.label)\" in Rick's settings")
    ]

    /// O(text length x words).
    static func inToolWords(_ text: String) -> String {
        toolWords.reduce(text) { $0.replacingOccurrences(of: $1.driver, with: $1.tool) }
    }

    /// Confirmed is the only effect that proves itself; the others say what the driver could or could not read back.
    static func verified(effect: String, status: String?) -> String {
        switch status ?? effect {
        case "confirmed", "satisfied": "true"
        case "partial", "suspected_noop", "unsatisfied", "none": "false"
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

    /// A menu item or control the app greys out until it is in front, which sends nothing, so asking again from the front is safe.
    var isDisabled: Bool { outcome != .sent && (code == "element_disabled" || message.localizedCaseInsensitiveContains("is disabled")) }

    /// Refusals that mean the app would not take background input, as opposed to an input that cannot be sent at all.
    var needsForeground: Bool { outcome == .refused && ["background_unavailable", "background_occluded", "foreground_unavailable"].contains(code ?? "") }

    var isStale: Bool { ["stale_element_token", "stale_bare_row", "invalid_element_token"].contains(code ?? "") }

    var wentForeground: Bool { delivery == "foreground" }

    /// What to do after a refusal that names no `next_call`, in the tool's own words.
    private static let nextByCode: [String: String] = [
        "element_disabled": "look, then use an enabled control or another route",
        "point_outside_window": "look with pixels=true, then aim inside the window",
        "target_occluded": "call windows, then pass the window that is in front",
        "window_minimized": "run computer launch with the app's name, then look again",
        "background_unavailable": "look at the window, then try another route; if the app ignores background input, ask the user to allow the real mouse and keyboard in Settings, or to do this step",
        "background_occluded": "look at the window, then try another route; if the app ignores background input, ask the user to allow the real mouse and keyboard in Settings, or to do this step",
        "foreground_unavailable": "run computer launch with the app's name, then repeat the action",
        "px_capture_unavailable": "look with pixels=true, then aim again with its coordinates",
        "px_frame_mismatch": "look with pixels=true, then aim again with its coordinates",
        "px_window_not_found": "call windows, then look with pixels=true",
        "window_target_not_found": "call windows, then pass window",
        "ambiguous_window_target": "call windows, then pass window",
        "window_id_not_found": "call windows, then pass window",
        "window_id_required": "call windows, then pass window",
        "stale_element_token": "look again, then use a fresh token",
        "stale_bare_row": "look again, then use a fresh token",
        "invalid_element_token": "look again, then use a fresh token",
        "stale_observation": "look again, then use a fresh token",
        "stale_target": "look again, then use a fresh token",
        "element_not_visible": "scroll it into view, or look and use another token",
        "element_bounds_unavailable": "scroll it into view, or look and use another token",
        "menu_path_unavailable": "look with the menu's name as target, then call menu with the exact path",
        "set_value_unavailable": "click the field, then type",
        "target_focus_unconfirmed": "look, click the field, then repeat",
        "lane_busy": "wait a moment, then repeat",
        "primary_target_busy": "wait a moment, then repeat",
        "permission_denied": "ask the user to check Rick's permissions",
        "permission_required": "ask the user to check Rick's permissions",
        "invalid_argument": "fix the fields of the call and repeat it",
        "invalid_arguments": "fix the fields of the call and repeat it",
        "desktop_coordinate_scope_required": "pass x and y as window pixels from look pixels=true",
        "session_required": "look at the app again",
        "session_not_started": "look at the app again"
    ]

    /// The `Next:` of a refusal: the driver's own, else one for its code, else the user.
    var nextStep: String { next ?? code.flatMap { Self.nextByCode[$0] } ?? "ask the user" }

    /// The driver's `next_call` as an instruction, or nil when the only safe move is to ask the user.
    static func words(_ call: JSONValue?) -> String? {
        switch call?["tool"]?.string {
        case "get_window_state": "look again"
        case "bring_forward": "run computer launch with the app's name, then look again"
        case "list_windows": "call windows"
        case "launch_app": "launch the app"
        case "check_permissions": "ask the user to check Rick's permissions"
        default: nil
        }
    }

    /// `what` names the action, such as `click "Save" [s0000002a:14]`. Read operations are safe to repeat; anything that sent input is not.
    /// `route` is how the act reached the app (background, real or real_fallback); the driver's own route then reads `via`.
    func line(_ what: String, read: Bool = false, foregroundApproved: Bool = false, route named: String? = nil) -> String {
        switch outcome {
        case .refused:
            return "NOT performed: \(message.brief(300).withoutFinalPeriod). effect=refused. Next: \(nextStep)."
        case .failed:
            if let partial { return "Failed: \(what). \(partial); effect=unverified retry=unsafe; look first, then type only what is missing or ask the user to say when to continue." }
            return "Failed: \(what). \(message.brief(300)) It may have partly run. effect=unverified retry=unsafe. Next: look before repeating."
        case .sent:
            let via = route.isEmpty ? "n/a" : route
            var line = "Done: \(what). effect=\(label) route=\(named.map { "\($0) via=\(via)" } ?? via) delivery=\(delivery.isEmpty ? "n/a" : delivery)\(pasted ? "+paste" : "") verified=\(verified) retry=\(read ? "safe" : "unsafe")"
            if wentForeground && !foregroundApproved { line += "\nWARNING: the driver brought the app to the front without approval. Tell the user, and do not continue until they say so." }
            return line
        }
    }
}

extension String {
    var withoutFinalPeriod: String { hasSuffix(".") ? String(dropLast()) : self }
}
