import Foundation
import RChat

/// What the driver says happened, in the words the model is told to act on.
struct ActionReport: Equatable {
    struct PartialTyping: Equatable {
        let delivered: Int
        /// How many characters were asked for, when the driver said and it is no fewer than were delivered.
        let total: Int?
        let cause: String

        var text: String { "Partially typed \(delivered)\(total.map { " of \($0)" } ?? "") characters before \(cause) (delivered_chars=\(delivered))" }
    }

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
    /// How the driver's events travelled (`hid_tap`, `hardware_pointer`), when it said.
    private(set) var eventRoute = ""
    /// Why a refusal was made, when the driver said, such as `real_pointer_disabled`.
    private(set) var reason: String?
    private(set) var verified = "unknown"
    private(set) var code: String?
    private(set) var message = ""
    /// The driver's own advice on a reply that went through, such as the page probe's.
    private(set) var hint: String?
    private(set) var next: String?
    /// Set when typing was cut short after some characters went out, so the text is partly in the field.
    private(set) var partial: PartialTyping?
    /// The titles of a menu the driver listed instead of pressing.
    private(set) var menuItems: [String]?
    /// The window's frame the driver read back after a `window` action, in screen points.
    private(set) var frame: CGRect?

    /// O(content blocks).
    init(_ result: JSONValue) {
        let data = result["structuredContent"]
        code = DriverReplies.refusalCode(result)
        reason = data?["reason"]?.string
        let text = result["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? ""
        let hint = data?["hint"]?.string ?? data?["error"]?["hint"]?.string
        message = Self.inToolWords(hint ?? data?["refusal"]?["message"]?.string ?? (text.isEmpty ? "the driver refused the operation" : text))
        next = Self.words(data?["next_call"])
        menuItems = data?["menu_items"]?.array?.compactMap(\.string)
        frame = DriverReplies.frame(data?["frame"])
        let isRefusal = data?["effect"] == .string("refused") || data?["status"] == .string("refused") || data?["refusal"] != nil
            || (result["isError"] == .bool(true) && Self.sentNothing.contains(code ?? ""))
        if isRefusal {
            let delivered = data?["delivered_chars"]?.integer ?? 0
            guard delivered > 0 else { outcome = .refused; effect = "refused"; return }
            let cause = data?["reason"]?.string == "user_took_over" ? "the user took over" : "the app lost the front"
            let total = data?["requested_chars"]?.integer.flatMap { $0 >= delivered ? $0 : nil }
            outcome = .failed; effect = "partial"
            partial = PartialTyping(delivered: delivered, total: total, cause: cause)
            return
        }
        if result["isError"] == .bool(true) { outcome = .failed; message = text.isEmpty ? "the driver reported an error" : Self.inToolWords(text); return }
        effect = data?["effect"]?.string ?? ""
        self.hint = data?["hint"]?.string
        route = data?["route"]?.string ?? ""
        eventRoute = data?["event_route"]?.string ?? ""
        verified = Self.verified(effect: effect, status: data?["status"]?.string)
    }

    init(failure: String) { outcome = .failed; message = failure }

    /// The driver's own tool names in the words of the `computer` tool, the only vocabulary the model has.
    private static let toolWords: [(driver: String, tool: String)] = [
        ("list_windows", "windows"), ("window_ids", "window ids"), ("window_id", "window"), ("move_cursor", "hover"), ("capture_id", "screenshot"), ("max_elements", "amount"), ("type_text", "type"), ("invoke_menu", "menu"), ("launch_app", "launch"),
        ("app_control in settings.json", "\"\(ComputerPointerSetting.label)\" in Rick's settings")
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
        "stale_element", "invalid_element_token", "window_target_not_found", "target_mismatch", "no_vision",
        "window_id_not_found", "window_id_required", "background_unavailable", "foreground_unavailable", "invalid_argument",
        "invalid_arguments", "element_not_visible", "element_bounds_unavailable", "point_outside_window", "target_occluded", "target_focus_unconfirmed", "set_value_unavailable", "set_value_would_replace",
        "menu_path_unavailable", "px_capture_unavailable", "px_frame_mismatch", "px_window_not_found", "desktop_coordinate_scope_required", "lane_busy", "primary_target_busy",
        "permission_denied", "permission_required"
    ]

    /// A menu item or control the app greys out until it is in front, which sends nothing, so asking again from the front is safe.
    var isDisabled: Bool { outcome != .sent && message.localizedCaseInsensitiveContains("is disabled") }

    /// For keys Rick could not check against the focused field: a menu item gets them through where a field check is not needed.
    static let fieldUnreadableNext = "choose the item with menu, or click the field first; ask the user to type only when the focus is a password"

    /// What to do after a refusal that names no `next_call`, in the tool's own words.
    private static let nextByCode: [String: String] = [
        "point_outside_window": "get_window_state, then aim inside the window",
        "target_occluded": "windows, then pass the window that is in front",
        "background_unavailable": "get_window_state; if the step is still needed, use an element_token, a menu path or a keyboard shortcut",
        "foreground_unavailable": "get_window_state, then repeat the action once; if the app keeps losing the front, use set_value, menu or window",
        "user_took_over": "get_window_state to read what is true now, then continue; never resend the interrupted input",
        "app_not_found": "apps for the exact name or bundle id, then launch it",
        "px_capture_unavailable": "get_window_state, then aim again with its coordinates",
        "px_frame_mismatch": "get_window_state, then aim again with its coordinates",
        "px_window_not_found": "windows, then get_window_state",
        "window_target_not_found": "windows, then pass window",
        "window_id_not_found": "windows, then pass window",
        "window_id_required": "windows, then pass window",
        "stale_element": "get_window_state, then use an element_token from it",
        "invalid_element_token": "get_window_state, then use an element_token from it",
        "target_mismatch": "get_window_state for the app you mean, then act on it",
        "no_vision": "use an element_token from get_window_state; this model cannot read screenshots",
        "element_not_visible": "scroll it into view, or get_window_state and use another element_token",
        "element_bounds_unavailable": "scroll it into view, or get_window_state and use another element_token",
        "menu_path_unavailable": "get_window_state with the menu's name as text, then menu with the exact path",
        "set_value_unavailable": "click the field, then type",
        "field_unreadable": fieldUnreadableNext,
        "set_value_would_replace": "type at the caret, select what to replace first (Cmd-A), or make a new document (Cmd-N)",
        "target_focus_unconfirmed": "get_window_state, click the field, then repeat",
        "lane_busy": "wait a moment, then repeat",
        "primary_target_busy": "wait a moment, then repeat",
        "permission_denied": "ask the user to check Rick's permissions",
        "permission_required": "ask the user to check Rick's permissions",
        "invalid_argument": "fix the fields of the call and repeat it",
        "invalid_arguments": "fix the fields of the call and repeat it",
        "desktop_coordinate_scope_required": "pass x and y as window pixels from a screenshot",
        "window_op_unavailable": "the app does not offer that through accessibility: try its menu (Window > Move & Resize, Zoom or Minimize), a keyboard shortcut, or another window operation"
    ]

    /// What to do for a reason one code shares among several.
    private static let nextByReason: [String: String] = [
        "real_pointer_disabled": "use set_value, menu or window, or ask the user to turn on \"\(ComputerPointerSetting.label)\" in Rick's settings"
    ]

    /// The `Next:` of a refusal: the driver's own, else one for its reason or code, else an approach to try.
    var nextStep: String { next ?? reason.flatMap { Self.nextByReason[$0] } ?? code.flatMap { Self.nextByCode[$0] } ?? "get_window_state, then try the menu bar or a keyboard shortcut" }

    /// The driver's `next_call` as an instruction, or nil when the only safe move is to ask the user.
    static func words(_ call: JSONValue?) -> String? {
        switch call?["tool"]?.string {
        case "get_window_state": "get_window_state again"
        case "bring_forward": "launch the app, then get_window_state"
        case "list_windows": "windows"
        case "launch_app": "launch the app"
        case "check_permissions": "ask the user to check Rick's permissions"
        default: nil
        }
    }

    /// The model-facing effect: what the driver proved, and nothing a screenshot suggested. `confirmed` needs the driver's readback; any effect it did not name is `unverifiable`.
    var verdictEffect: String {
        switch outcome {
        case .refused: "refused"
        case .failed: partial == nil ? "unverifiable" : "partial"
        case .sent: ["confirmed", "partial", "suspected_noop"].contains(effect) ? effect : "unverifiable"
        }
    }

    /// How the input reached the app: `ax`, `global_input` (the real keyboard) or `hardware_pointer` (the real mouse).
    var routeName: String {
        guard outcome == .sent else { return "none" }
        guard ["cgevent", "key_events"].contains(route) else { return "ax" }
        return eventRoute == "hardware_pointer" ? "hardware_pointer" : "global_input"
    }

    /// The one-line JSON every act ends with, `ActionVerdict`. `what` names the action, such as `click "Save" [s0000002a:14]`; `next` is a safe
    /// read, or a different approach, never the same action again. Read-only calls are not acts and do not use this.
    func verdict(_ what: String, next call: [String: JSONValue]?, extra: [String: JSONValue] = [:]) -> String {
        let effect = verdictEffect
        let hint: String?
        let summary: String
        switch outcome {
        case .refused:
            summary = "NOT performed: \(message.brief(300).withoutFinalPeriod)"
            hint = "Nothing was sent. Next: \(nextStep)."
        case .failed:
            summary = "Failed: \(what). \(partial?.text ?? message.brief(300))"
            hint = "Some input may have landed. Read the window below before repeating anything; never resend the whole input."
        case .sent:
            summary = "Done: \(what)"
            switch effect {
            case "confirmed": hint = nil
            case "suspected_noop":
                hint = self.hint ?? "Delivered, but nothing changed. Check the window below; if the step is still needed, try a different approach: the element_token instead of pixels, a menu path or a keyboard shortcut."
            case "partial": hint = self.hint ?? "Only part of it landed. Check the window below and finish what is missing."
            default: hint = self.hint ?? "Delivered, not proven. Check the window below before acting again; never resend the same input to find out."
            }
        }
        let errorCode: String? = switch outcome {
        case .refused: code ?? "refused"
        case .failed: partial != nil ? "partial_input" : code ?? "outcome_unknown"
        case .sent: nil
        }
        return ActionVerdict.text(effect: effect, route: routeName, summary: summary, hint: hint,
                                  next: effect == "confirmed" ? nil : call, code: errorCode, extra)
    }

    /// A read's one line: what was asked and what the driver said.
    func sentence(_ what: String) -> String {
        switch outcome {
        case .refused: "NOT performed: \(message.brief(300).withoutFinalPeriod). Next: \(nextStep)."
        case .failed: "Failed: \(what). \(message.brief(300))"
        case .sent: "\(what): verified=\(verified). \(message.brief(300))"
        }
    }
}

/// The shape every act ends with, as one line of JSON the model reads: `effect` (`confirmed`, `partial`, `unverifiable`, `suspected_noop`, `refused`), `route`, `verified`
/// (true only for `confirmed`, which needs readback), `summary`, `hint`, `next_call` (a safe read), `error_code`, and an optional `warning`, `new_windows` or `closed_windows`.
enum ActionVerdict {
    static func text(effect: String, route: String, summary: String, hint: String?, next: [String: JSONValue]?, code: String?, _ extra: [String: JSONValue] = [:]) -> String {
        var fields: [String: JSONValue] = ["effect": .string(effect), "route": .string(route), "verified": .bool(effect == "confirmed"),
                                           "summary": .string(summary), "hint": hint.map { .string($0) } ?? .null, "next_call": next.map { .object($0) } ?? .null,
                                           "error_code": code.map { .string($0) } ?? .null]
        fields.merge(extra) { _, new in new }
        return JSONValue.object(fields).json
    }

    /// How every hint names the window an act's reply carries after its verdict.
    static let below = "the window below"

    /// The verdict at the head of `text` once it is known whether the window was read after the act. With it attached, a `next_call` that only reads it is dropped; without it, no hint points below.
    static func settled(_ text: String, windowAttached: Bool) -> String {
        guard var verdict = parse(text)?.object else { return text }
        if windowAttached {
            let call = verdict["next_call"]
            if call?["action"] == .string(ComputerOperation.get_window_state.rawValue), Set((call?.object ?? [:]).keys).isSubset(of: ["action", "app", "window"]) { verdict["next_call"] = .null }
        } else if let hint = verdict["hint"]?.string {
            verdict["hint"] = .string(hint.replacingOccurrences(of: below, with: "the window (get_window_state)"))
        }
        let rest = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first.map { "\n" + $0 } ?? ""
        return JSONValue.object(verdict).json + rest
    }

    /// `{"action": "get_window_state", "app": ..., "window": ...}`: the read that settles an unknown outcome.
    static func read(_ action: ComputerOperation = .get_window_state, app: String = "", window: Int? = nil) -> [String: JSONValue] {
        var call: [String: JSONValue] = ["action": .string(action.rawValue)]
        if !app.isEmpty { call["app"] = .string(app) }
        if let window, window != 0 { call["window"] = .number(Double(window)) }
        return call
    }

    /// An act as the call that repeats it: its action, target, text and keys.
    static func call(_ a: ComputerAction) -> [String: JSONValue] {
        var call = read(a.action, app: a.appName, window: a.window)
        for (key, value) in [("element_token", a.token), ("end_element_token", a.endToken), ("text", a.body), ("keys", a.keyChord), ("modifiers", a.held)] where !value.isEmpty { call[key] = .string(value) }
        if a.aimed { call["x"] = .number(Double(a.x ?? 0)); call["y"] = .number(Double(a.y ?? 0)) }
        for (key, value) in [("end_x", a.end_x), ("end_y", a.end_y), ("width", a.width), ("height", a.height), ("count", a.count)] { if let value { call[key] = .number(Double(value)) } }
        if a.button == .right { call["button"] = .string("right") }
        return call
    }

    /// The verdict at the head of a reply, or nil when the first line is not one.
    static func parse(_ reply: String) -> JSONValue? {
        guard reply.hasPrefix("{"), let line = reply.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first,
              let value = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)), value["effect"] != nil else { return nil }
        return value
    }
}

extension String {
    var withoutFinalPeriod: String { hasSuffix(".") ? String(dropLast()) : self }
}
