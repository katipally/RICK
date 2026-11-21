import RChat

/// What `run_steps` accepts, taken from the driver's own schemas, checked before the call is sent: the driver stops at the first fault it finds, this names every fault and the right shape in one refusal.
enum CuaBatchCheck {
    static let example = #"{"pid":123,"window_id":45,"steps":[{"tool":"click","args":{"element_token":"s0000002a:11"}},{"tool":"type_text","args":{"text":"hi"}}],"observe":{}}"#

    private static let batchable: Set = ["click", "double_click", "right_click", "set_value", "type_text", "press_key", "hotkey", "scroll", "drag", "move_cursor"]
    /// Names the driver maps onto a batchable tool, and the reads it skips between steps, so they are no fault.
    private static let tolerated: Set = ["press", "key", "keypress", "type", "set", "hover", "mouse_move", "triple_click", "return", "enter", "tab", "escape", "esc", "space", "backspace", "up", "down", "left", "right",
                                         "home", "end", "pageup", "pagedown", "get_window_state", "zoom", "list_windows", "verify_state", "get_desktop_state", "get_browser_state"]
    private static let stepKeys: Set = ["tool", "args", "wait_for", "expect", "timeout_ms"]
    /// Beside a tool's own arguments, a step may name its target by these.
    private static let targeting: Set = ["role", "name", "label", "nth", "app", "window"]
    private static let windowKeys: Set = ["pid", "window_id", "app", "window", "element_token"]
    private static let maxSteps = 64
    private static let maxChecks = 4
    private static let properties: [String: Set<String>] = Dictionary(uniqueKeysWithValues: CuaToolCatalog.bundled.entries.map { ($0.name, Set($0.schema["properties"]?.object?.keys.filter { $0 != "session" } ?? [])) })

    /// The refusal for a malformed `run_steps` call, or nil when its shape is one the driver takes. O(size of the call).
    static func refusal(_ arguments: JSONValue) -> CuaRefusal? {
        let found = problems(of: arguments)
        guard !found.isEmpty else { return nil }
        return CuaRefusal(code: "invalid_batch", message: "Nothing ran: this run_steps call is malformed.\n" + found.map { "- " + $0 }.joined(separator: "\n")
                          + "\nShape: \(example)\nA step is {tool, args} with only that tool's own arguments in args. A failed step stops the batch, so read the window before going on.")
    }

    private static func problems(of call: JSONValue) -> [String] {
        guard let call = call.object else { return ["the arguments must be an object"] }
        var faults = call.keys.sorted().filter { properties["run_steps"]?.contains($0) != true && $0 != "session" }.map { "`\($0)` is not a run_steps argument" }
        guard let steps = call["steps"]?.array, !steps.isEmpty else { return faults + ["`steps` must be a non-empty array"] }
        if steps.count > maxSteps { faults.append("at most \(maxSteps) steps, got \(steps.count)") }
        for (index, step) in steps.enumerated() { faults += problems(ofStep: step).map { "step \(index + 1): " + $0 } }
        if let observe = call["observe"], observe != .null {
            if observe != .bool(true), observe.object == nil { faults.append("`observe` must be {} or an object of get_window_state arguments") }
            else if observe.object?["window_id"]?.int == 0 { faults.append("observe: window_id 0 is not a window; take it from list_windows") }
            else if !(observe["pid"] != nil && observe["window_id"] != nil), !names(window: .object(call.filter { $0.key != "observe" })) { faults.append("observe has no window: put pid and window_id on run_steps, or inside observe") }
        }
        return faults
    }

    private static func problems(ofStep raw: JSONValue) -> [String] {
        guard let step = raw.object else { return ["must be an object {tool, args}"] }
        let named = step["tool"]
        let extras = step.filter { !stepKeys.contains($0.key) && $0.value != .null && ($0.value != .object([:]) || named == nil) }
        let hasArgs = step["args"].map { $0 != .null } ?? false
        var faults: [String] = []
        var tool: String?
        var args: JSONValue?
        if let named {
            guard let name = named.string else { return ["`tool` must be a string"] }
            if hasArgs, !extras.isEmpty { faults.append("`\(extras.keys.sorted().joined(separator: "`, `"))` sits beside `args`; put it inside args (a default delivery_mode goes on run_steps itself)") }
            tool = name
            args = hasArgs ? step["args"] : extras.isEmpty ? nil : JSONValue.object(extras)
        } else if extras.count == 1, let (name, value) = extras.first {
            if hasArgs { faults.append("`\(name)` already carries the arguments; drop `args`") }
            tool = name
            args = value
        } else if !extras.isEmpty {
            return ["one action per step, got `\(extras.keys.sorted().joined(separator: "`, `"))`"]
        } else if step["wait_for"] == nil, step["expect"] == nil {
            return ["empty step: give {tool, args} or a wait_for or expect check"]
        }
        if let tool {
            if batchable.contains(tool) {
                if let args, args != .null {
                    let allowed = (properties[tool] ?? []).union(targeting).union(tool == "scroll" ? ["dx", "dy"] : [])
                    let unknown = (args.object?.keys.filter { !allowed.contains($0) } ?? []).sorted()
                    if args.object == nil { faults.append("`args` must be an object") }
                    else if !unknown.isEmpty { faults.append("\(tool) has no argument `\(unknown.joined(separator: "`, `"))`; its arguments are \((properties[tool] ?? []).sorted().joined(separator: ", "))") }
                }
            } else if !tolerated.contains(tool) {
                faults.append("`\(tool)` cannot run in a batch, only \(batchable.sorted().joined(separator: ", ")); call it on its own")
            }
        }
        if let expect = step["expect"], expect != .null {
            if let checks = expect.array { if checks.isEmpty || checks.count > maxChecks { faults.append("`expect` holds 1 to \(maxChecks) checks, never []") } }
            else if expect.object == nil { faults.append("`expect` must be a check or a list of checks") }
        }
        if let wait = step["wait_for"], wait != .null, wait.object == nil { faults.append("`wait_for` must be a check object") }
        if let timeout = step["timeout_ms"], timeout != .null, !(timeout.int.map { (0...10_000).contains($0) } ?? false) { faults.append("`timeout_ms` must be an integer 0 to 10000") }
        return faults
    }

    /// Whether anything in a call names a window or an app, for `observe` to read.
    private static func names(window value: JSONValue) -> Bool {
        switch value {
        case .object(let fields): fields.contains { windowKeys.contains($0.key) || names(window: $0.value) }
        case .array(let items): items.contains(where: names(window:))
        default: false
        }
    }
}
