import AppKit
import Foundation
import RChat
import RHome

/// What a driver call passes before it runs, and the audit rows around it. Every acting call, and every step of a `run_steps`, spends the turn's budget, claims its app for the task,
/// asks where the app, a pane, a control or a typed line needs the person, and goes on the audit log. A read, alone or as a step, goes on the log and asks nothing.
@MainActor
final class DriverTurnGate {
    typealias Audit = @MainActor @Sendable (_ action: String, _ summary: String, _ risk: Risk) async throws -> @MainActor @Sendable (_ result: String) async -> Void
    typealias Running = @MainActor @Sendable (pid_t) -> (bundleID: String, name: String)?

    private struct Open {
        let close: @MainActor @Sendable (String) async -> Void
        let began: ContinuousClock.Instant
    }

    /// Reads that say nothing about an app or a screen, so they need no audit row.
    private static let unaudited: Set<String> = ["get_cursor_position"]
    /// Apps whose composer sends on Return.
    private static let chatApps: Set<String> = ["com.apple.mobilesms", "com.tinyspeck.slackmacgap", "com.hnc.discord", "ru.keepcoder.telegram", "org.telegram.desktop", "net.whatsapp.whatsapp",
                                                "desktop.whatsapp", "com.microsoft.teams2", "com.microsoft.teams", "org.whispersystems.signal-desktop", "com.facebook.archon"]
    private static let rememberedRows = 4000
    /// The acts the driver itself waits on after (its `post_action_wait` tools). A `run_steps` batch counts by its steps.
    private static let settling: Set<String> = ["click", "double_click", "right_click", "drag", "scroll", "type_text", "press_key", "hotkey", "set_value"]
    private static let tokenRow = /^[\s+~]*(?:- )?\[(\d+)\] (\S+)(?: "((?:[^"\\]|\\.)*)")?(?: = "(?:[^"\\]|\\.)*")?(?: \(([^)]*)\))?/
    private static let looseRow = /^[\s+~]*(?:- )?\[(\d+)\]/
    private static let windowControls: Set<String> = ["AXCloseButton", "AXZoomButton", "AXMinimizeButton", "AXFullScreenButton"]
    /// What macOS calls those four buttons, which a markdown read shows in place of a subrole.
    private static let windowControlLabels: Set<String> = ["close button", "minimize button", "zoom button", "full screen button"]

    private let consent: AppConsent
    private let budget: ComputerBudget
    private let audit: Audit
    private let status: ComputerUseStatus
    private let awake: DisplayAwake
    private let readOnly: Bool
    private let controlOn: @MainActor () -> Bool
    private let taskID: TaskID?
    private let running: Running
    private let panes: @Sendable (pid_t) async -> [String]
    private let seesImages: @Sendable () async -> Bool
    private let settle: ActSettle
    private var owners: [String: pid_t] = [:]
    private var rows: [String: (role: String, label: String)] = [:]
    private var subroles: [String: String] = [:]
    private var windows: [String: Int] = [:]
    /// A snapshot whose read said "no change" repeats the rows of the one it was compared with.
    private var carried: [String: String] = [:]
    private var lean = LeanRead()
    private var leaned: [JSONValue: LeanRead.Reason] = [:]
    private(set) var frames = DriverFrames()
    private var target: pid_t?
    private var open: [JSONValue: [[Open]]] = [:]
    /// Whether any driver call has been made this turn, so an element token can already mean something.
    private(set) var used = false

    init(consent: AppConsent, budget: ComputerBudget, audit: @escaping Audit, status: ComputerUseStatus, awake: DisplayAwake, readOnly: Bool, taskID: TaskID?, controlOn: @escaping @MainActor () -> Bool,
         running: @escaping Running = DriverTurnGate.runningApp, panes: @escaping @Sendable (pid_t) async -> [String] = DriverTurnGate.sidebarPanes,
         seesImages: @escaping @Sendable () async -> Bool = { true }, settle: ActSettle = ActSettle()) {
        self.consent = consent; self.budget = budget; self.audit = audit; self.status = status; self.awake = awake; self.readOnly = readOnly; self.taskID = taskID
        self.controlOn = controlOn; self.running = running; self.panes = panes; self.seesImages = seesImages; self.settle = settle
    }

    /// The gate, the closing hook, the result refiner and the call's wording, in the shapes `DriverToolCatalog.tools` takes.
    var hooks: (gate: DriverGate, after: DriverAfter, refine: DriverRefine, describe: DriverDescribe, locate: DriverLocate) {
        ({ [self] tool, arguments in try await before(tool, arguments) }, { [self] tool, arguments, result in await after(tool, arguments, result) },
         { [self] tool, arguments, result in await refine(tool, arguments, result) }, { [self] tool, arguments in await describe(tool, arguments) },
         { [self] arguments in await located(arguments) })
    }

    /// The pid and window the snapshot of the call's element token was read of.
    func located(_ arguments: JSONValue) -> [String: JSONValue] {
        guard let snapshot = arguments["element_token"]?.string.map({ String($0.prefix { $0 != ":" }) }) else { return [:] }
        var known: [String: JSONValue] = [:]
        known["pid"] = owners[snapshot].map { .number(Double($0)) }
        known["window_id"] = windows[snapshot].map { .number(Double($0)) }
        return known
    }

    /// What the call is shown as while it runs: its first call's app and control, as far as this turn has read them, and how many more a `run_steps` batch makes.
    func describe(_ tool: String, _ arguments: JSONValue) -> String {
        let calls = DriverToolNames.calls(tool, arguments)
        guard let first = calls.first else { return DriverActivity.line(tool, arguments.object ?? [:]) }
        let element = first.arguments["element_token"]?.string.flatMap { known($0)?.label }
        return DriverActivity.line(first.tool, first.arguments, app: appName(of: first), element: element, more: calls.count - 1)
    }

    // MARK: Before

    func before(_ tool: String, _ arguments: JSONValue) async throws -> JSONValue {
        if tool == "run_steps", let invalid = DriverBatchCheck.refusal(arguments) { throw invalid }
        used = true
        awake.on()
        let calls = DriverToolNames.calls(tool, arguments)
        if readOnly { try refuseChanges(calls) }
        let pins = try refuseBlind(calls)
        var opened: [Open] = []
        do {
            for call in calls {
                if DriverToolNames.observation.contains(call.tool) {
                    if !Self.unaudited.contains(call.tool) { opened.append(Open(close: try await audit("observe", summary(call, resolve(call)), .read), began: .now)) }
                    continue
                }
                try budget.spend()
                let app = resolve(call)
                if let app {
                    try await authorize(call, app)
                    status.start(app: app.name)
                } else {
                    try requireControl()
                }
                opened.append(Open(close: try await audit(Self.verb(call.tool), summary(call, app), .system), began: .now))
            }
            if tool == "run_steps", arguments["observe"] != nil {
                let call = (tool: tool, arguments: arguments.object ?? [:])
                opened.append(Open(close: try await audit("observe", summary(call, resolve(call)), .read), began: .now))
            }
        } catch {
            for item in opened { await item.close("refused before it ran") }
            throw error
        }
        if !opened.isEmpty { open[Self.key(tool, arguments), default: []].append(opened) }
        return await prepared(tool, Self.pinning(tool, arguments, pins))
    }

    /// `arguments` as they go to the driver. A window read the model did not ask a picture of may go without one; an act is first measured, so it can be judged by what it changed.
    private func prepared(_ tool: String, _ arguments: JSONValue) async -> JSONValue {
        if tool == "get_window_state", var fields = arguments.object {
            let window = fields["window_id"]?.int, pid = fields["pid"]?.int.map(pid_t.init)
            let sensitive = pid.map(isSensitive) ?? true
            guard let reason = await lean.reason(for: fields, window: window, sees: seesImages, glance: { sensitive ? nil : await settle.glance(window) }) else { return arguments }
            fields["include_screenshot"] = .bool(false)
            if leaned.count >= 8 { leaned = [:] }
            leaned[.object(fields)] = reason
            return .object(fields)
        }
        let calls = DriverToolNames.calls(tool, arguments)
        if let target = settleTarget(calls) { await settle.prepare(target) }
        else { for call in calls where !DriverToolNames.observation.contains(call.tool) { pid(of: call).map(settle.forget) } }
        return arguments
    }

    private func refuseChanges(_ calls: [(tool: String, arguments: [String: JSONValue])]) throws {
        let boundary = DriverRefusal(code: "read_only_boundary", message: "No input was dispatched. This request forbids editing. Use list_apps, list_windows or get_window_state to read, launch_app with a url or bring_to_front or scroll to navigate, then return the requested draft in chat.")
        for call in calls where !DriverToolNames.observation.contains(call.tool) && !DriverToolNames.navigates(call.tool, call.arguments) { throw boundary }
    }

    /// Refuses what a model gets wrong blind: window id 0, a key or typing with no app to receive it, which would go to the frontmost app, and a press on a title-bar control or on a button nothing describes.
    /// Returns the pid each keystroke call is pinned to, by the call's place in `calls`.
    private func refuseBlind(_ calls: [(tool: String, arguments: [String: JSONValue])]) throws -> [Int: pid_t] {
        var pins: [Int: pid_t] = [:]
        for (index, call) in calls.enumerated() {
            if call.arguments["window_id"]?.int == 0 { throw DriverRefusal(code: "invalid_window_id", message: "window_id 0 is not a window. Take window_id from list_windows for the app's pid.") }
            switch call.tool {
            case "press_key", "hotkey", "type_text": pins[index] = try keystrokePid(call)
            case "click", "double_click", "right_click": try refuseUnread(call); try refuseBlindPress(call)
            case "set_value", "scroll": try refuseUnread(call)
            default: break
            }
        }
        return pins
    }

    /// The one process a keystroke goes to, from its pid, its element token or its app name, which must all agree. Keys sent without a pid land in the frontmost app, which may be the user's terminal.
    private func keystrokePid(_ call: (tool: String, arguments: [String: JSONValue])) throws -> pid_t {
        let arguments = call.arguments
        let given = arguments["pid"]?.int.map(pid_t.init).flatMap { $0 > 0 ? $0 : nil }
        let owner = arguments["element_token"]?.string.flatMap { owners[String($0.prefix { $0 != ":" })] }
        let name = arguments["app"]?.string, named = name.flatMap(Self.pid(named:))
        guard let pid = given ?? owner ?? named else {
            if let name { throw DriverRefusal(code: "app_not_running", message: "No input was sent: \(name) is not running. Launch it with launch_app and pass the pid it returns.") }
            throw DriverRefusal(code: "missing_target_pid", message: "No input was sent: \(call.tool) names no app, so it would go to whatever app is in front, which may be the user's terminal. Pass the app's pid (from list_apps or launch_app) on the call, or on run_steps for its steps.")
        }
        guard pid != getpid() else { throw DriverRefusal(code: "own_process", message: "No input was sent: pid \(pid) is Rick itself, not the app to drive. Use the target app's pid.") }
        guard let app = running(pid) else { throw DriverRefusal(code: "target_gone", message: "No input was sent: pid \(pid) is not a running app. Read it again with list_apps or launch_app.") }
        if let owner, owner != pid { throw DriverRefusal(code: "wrong_target", message: "No input was sent: element_token belongs to pid \(owner), not pid \(pid). Pass the pid the token came from.") }
        if let name, ![app.bundleID, app.name].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            throw DriverRefusal(code: "wrong_target", message: "No input was sent: pid \(pid) is \(app.name), not \(name). Pass the pid of the app you mean.")
        }
        if KnownApps.terminals.contains(app.bundleID.lowercased()) || app.bundleID == Bundle.main.bundleIdentifier {
            throw DriverRefusal(code: "protected_target", message: "No input was sent: pid \(pid) is \(app.name), a terminal or Rick itself, where keys can run commands or land in the user's own session. Use the shell tool for commands; if the user really wants keys sent to \(app.name), ask them to do it themselves.")
        }
        return pid
    }

    /// `arguments` with the pid each keystroke call was pinned to written into it, so the driver never has to guess the target.
    private static func pinning(_ tool: String, _ arguments: JSONValue, _ pins: [Int: pid_t]) -> JSONValue {
        guard !pins.isEmpty, var fields = arguments.object else { return arguments }
        func pinned(_ args: [String: JSONValue], _ pid: pid_t) -> JSONValue { .object(args.merging(["pid": .number(Double(pid))]) { $1 }) }
        guard tool == "run_steps" else { return pinned(fields, pins.values.first ?? 0) }
        var call = 0
        fields["steps"] = .array((fields["steps"]?.array ?? []).map { raw in
            guard let step = DriverToolNames.step(raw) else { return raw }
            defer { call += 1 }
            guard let pid = pins[call] else { return raw }
            let checks = raw.object?.filter { ["wait_for", "expect", "timeout_ms"].contains($0.key) } ?? [:]
            return .object(checks.merging(["tool": .string(step.name), "args": pinned(step.args, pid)]) { $1 })
        })
        return .object(fields)
    }

    /// An element token whose snapshot this turn read but whose row no read printed: after a changed or filtered read the row numbers of unchanged rows moved, so the same number can name another control. Refused, since the driver would act on whatever sits there.
    private func refuseUnread(_ call: (tool: String, arguments: [String: JSONValue])) throws {
        guard let token = call.arguments["element_token"]?.string, owners[String(token.prefix { $0 != ":" })] != nil, known(token) == nil else { return }
        throw DriverRefusal(code: "unread_element", message: "No input was sent: \(token) was never printed by a read of its window, so it may name a different control than you mean (row numbers shift when the window changes, and a changed or filtered read prints only some rows). An unchanged row keeps the token it was printed with. Otherwise call get_window_state again for the window (since null for the full tree, or a query for the control) and use the element_token it prints.")
    }

    private func known(_ token: String) -> (role: String, label: String)? {
        if let known = rows[token] { return known }
        guard let colon = token.firstIndex(of: ":"), let base = carried[String(token[..<colon])] else { return nil }
        return rows[base + token[colon...]]
    }

    private func refuseBlindPress(_ call: (tool: String, arguments: [String: JSONValue])) throws {
        guard let token = call.arguments["element_token"]?.string, let row = known(token), ["axbutton", "button"].contains(row.role.lowercased()) else { return }
        let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if subroles[token].map(Self.windowControls.contains) == true || Self.windowControlLabels.contains(label.lowercased()) || (label.isEmpty && frames.inTitleBar(token: token) == true) {
            throw DriverRefusal(code: "unlabeled_window_control", message: "No click was sent: \(token) is a window title-bar control (close, minimize, zoom or full screen), and pressing one blind closes, zooms or full-screens the window. Use set_window_frame to move or resize, hotkey cmd+w to close, or invoke_menu on the Window menu (Minimize, Zoom) or the View menu (Enter Full Screen).")
        }
        if label.isEmpty, frames.frame(ofToken: token) == nil {
            throw DriverRefusal(code: "undescribed_button", message: "No click was sent: \(token) is a button with no label and no known place, so pressing it is a blind guess. Read the window again with get_window_state tree_format \"elements\" (it adds each control's frame) or zoom into the area, then act on a described control, invoke_menu or a hotkey.")
        }
    }

    private func requireControl() throws {
        guard controlOn() else { throw ChatError.declined("Rick's control of apps is switched off, so nothing was done. The user can turn on \"\(AppControlGate.setting)\" in Connections, Apps. Do not retry unless they do.") }
    }

    /// The app a call acts in: a launch names it, anything else by process id, else by the snapshot its element token came from, else by name, else the app the turn last worked in. Nil when none can be told.
    private func resolve(_ call: (tool: String, arguments: [String: JSONValue])) -> (bundleID: String, name: String, pid: pid_t?)? {
        let arguments = call.arguments
        if call.tool == "launch_app" {
            let bundle = arguments["bundle_id"]?.string, name = arguments["name"]?.string
            guard let id = bundle ?? name else { return nil }
            return (id, name ?? id, nil)
        }
        guard let pid = pid(of: call) else { return nil }
        target = pid
        return running(pid).map { ($0.bundleID, $0.name, pid) }
    }

    /// The process a call is for: its own pid, else its element token's, its app's, or the one this turn last worked in.
    private func pid(of call: (tool: String, arguments: [String: JSONValue])) -> pid_t? {
        let arguments = call.arguments
        let token = arguments["element_token"]?.string.flatMap { owners[String($0.prefix { $0 != ":" })] }
        let named = arguments["app"]?.string.flatMap(Self.pid(named:))
        return arguments["pid"]?.int.map(pid_t.init) ?? token ?? named ?? target
    }

    /// The app's name as `resolve` would find it, without making it the turn's target.
    private func appName(of call: (tool: String, arguments: [String: JSONValue])) -> String? {
        if call.tool == "launch_app" { return call.arguments["name"]?.string ?? call.arguments["bundle_id"]?.string }
        return pid(of: call).flatMap(running)?.name
    }

    private func authorize(_ call: (tool: String, arguments: [String: JSONValue]), _ app: (bundleID: String, name: String, pid: pid_t?)) async throws {
        let label = call.arguments["element_token"]?.string.flatMap { known($0) }
        let intent = Self.intent(call, label: label?.label, app: app.name)
        try await consent.authorizeApp(bundleID: app.bundleID, appName: app.name, action: intent)
        if SensitiveAppList.isSettings(app.bundleID), let pid = app.pid {
            try await consent.authorizePane(bundleID: app.bundleID, appName: app.name, windowTitle: "", sidebarIDs: await panes(pid), action: intent)
        }
        let facts = try Self.risk(call, label: label, bundleID: app.bundleID)
        if let risk = facts.risk { try await consent.authorize(bundleID: app.bundleID, appName: app.name, action: intent, destructiveTarget: risk, detail: facts.detail, payment: facts.payment, quits: facts.quits) }
        try Task.checkCancellation()
    }

    /// The window an act is judged by: the first call that is settled, in its app. Nil when no call is, or its app is not running.
    private func settleTarget(_ calls: [(tool: String, arguments: [String: JSONValue])]) -> ActSettle.Target? {
        guard let call = calls.first(where: { Self.settling.contains($0.tool) }), let pid = pid(of: call) else { return nil }
        let window = call.arguments["window_id"]?.int ?? call.arguments["element_token"]?.string.flatMap { windows[String($0.prefix { $0 != ":" })] }
        return ActSettle.Target(pid: pid, window: window, glances: window != nil && !isSensitive(pid), pixelAct: call.arguments["element_token"] == nil)
    }

    private func isSensitive(_ pid: pid_t) -> Bool {
        running(pid).map { consent.isSensitive(bundleID: $0.bundleID, appName: $0.name) } ?? true
    }

    // MARK: After

    func after(_ tool: String, _ arguments: JSONValue, _ result: JSONValue?) async {
        let key = Self.key(tool, arguments)
        let closing = open[key]?.first
        open[key] = open[key].flatMap { $0.count > 1 ? Array($0.dropFirst()) : nil }
        if let result {
            remember(result)
            frames.record(result, arguments: arguments)
            if let observed = result["structuredContent"]?["observation"]?["state"] { frames.record(.object(["structuredContent": observed]), arguments: arguments) }
            if let pid = (result["structuredContent"]?["pid"]?.int ?? arguments["pid"]?.int).map(pid_t.init) {
                target = pid
                TaskControl.shared.note(window: result["structuredContent"]?["window_id"]?.int ?? arguments["window_id"]?.int, pid: pid, for: taskID)
            }
        }
        let fields = result.map(DriverRender.fields(of:))
        let words = [("effect", fields?["effect"]?.string ?? "cancelled"), ("error_code", fields?["error_code"]?.string)].compactMap { name, value in value.map { "\(name)=\($0)" } }.joined(separator: " ")
        for item in closing ?? [] { await item.close(words + " ms=\(Int((ContinuousClock.now - item.began) / .milliseconds(1)))") }
    }

    /// The result the model reads: a window read says when its screenshot was left out and is remembered as what the model holds, and an act that worked says whether its window changed. Never touches the verdict.
    func refine(_ tool: String, _ arguments: JSONValue, _ result: JSONValue) async -> JSONValue {
        guard DriverRender.succeeded(result) else { return result }
        if tool == "get_window_state" { return await refinedRead(arguments, result) }
        guard let target = settleTarget(DriverToolNames.calls(tool, arguments)), let line = await settle.settle(target) else { return result }
        return DriverRender.noting(line, in: result)
    }

    private func refinedRead(_ arguments: JSONValue, _ result: JSONValue) async -> JSONValue {
        let omitted = leaned.removeValue(forKey: arguments)
        guard let structured = result["structuredContent"], let window = structured["window_id"]?.int ?? arguments["window_id"]?.int else { return result }
        let pictured = (result["content"]?.array ?? []).contains { $0["type"]?.string == "image" }
        let sensitive = (structured["pid"]?.int ?? arguments["pid"]?.int).map { isSensitive(pid_t($0)) } ?? true
        lean.record(window: window, labelled: Self.labelled(structured), query: arguments["query"]?.string?.isEmpty == false, image: pictured && !sensitive ? await settle.glance(window) : nil)
        return omitted.map { DriverRender.noting($0.line, in: result) } ?? result
    }

    /// How many rows of a window read carry a label. O(rows).
    private static func labelled(_ structured: JSONValue) -> Int {
        let elements = structured["elements"]?.array ?? []
        if !elements.isEmpty { return elements.count { $0["label"]?.string?.isEmpty == false } }
        return (structured["tree_markdown"]?.string ?? "").split(separator: "\n").count { line in line.firstMatch(of: tokenRow).flatMap { $0.output.3 ?? $0.output.4 }?.isEmpty == false }
    }

    /// The rows of a window read, by token, so a later act names its control and is judged by it. Bounded, and dropped whole when full.
    private func remember(_ result: JSONValue) {
        guard let structured = result["structuredContent"] else { return }
        learn(structured)
        if let observed = structured["observation"]?["state"] { learn(observed) }
    }

    private func learn(_ structured: JSONValue) {
        guard let snapshot = structured["snapshot_id"]?.string else { return }
        if rows.count > Self.rememberedRows { rows = [:]; owners = [:]; subroles = [:]; windows = [:]; carried = [:] }
        if structured["since_status"]?.string == "no_change", let base = structured["since"]?.string, base != snapshot { carried[snapshot] = carried[base] ?? base }
        if let pid = structured["pid"]?.int { owners[snapshot] = pid_t(pid) }
        if let window = structured["window_id"]?.int { windows[snapshot] = window }
        for element in structured["elements"]?.array ?? [] {
            if let token = element["element_token"]?.string {
                rows[token] = (element["role"]?.string ?? "", element["label"]?.string ?? "")
                subroles[token] = element["subrole"]?.string
            }
        }
        let diff = (structured["tree_diff"]?.string ?? "").split(separator: "\n").filter { $0.hasPrefix("+") || $0.hasPrefix("~") }
        for line in (structured["tree_markdown"]?.string ?? "").split(separator: "\n") + diff {
            if let row = line.firstMatch(of: Self.tokenRow) { rows[snapshot + ":" + row.output.1] = (String(row.output.2), String(row.output.3 ?? row.output.4 ?? "")) }
            else if let index = line.firstMatch(of: Self.looseRow) { rows[snapshot + ":" + index.output.1] = ("", "") }
        }
    }

    // MARK: Words

    static func verb(_ tool: String) -> String {
        switch tool {
        case "click", "double_click", "right_click": "click"
        case "type_text", "set_value": "type"
        case "press_key": "key"
        case "hotkey": "hotkey"
        case "invoke_menu": "menu"
        case "launch_app": "launch"
        case "set_window_frame", "bring_to_front": "window"
        case "scroll": "scroll"
        case "drag": "drag"
        default: "act"
        }
    }

    private static func key(_ tool: String, _ arguments: JSONValue) -> JSONValue { .object([tool: arguments]) }

    /// What the audit log says was asked: the app, the control's role and label, and where it was aimed. Typed text is only counted, and single keys are left out, since they may spell it.
    private func summary(_ call: (tool: String, arguments: [String: JSONValue]), _ app: (bundleID: String, name: String, pid: pid_t?)?) -> String {
        let arguments = call.arguments
        var parts = ["tool=\(call.tool)", "app=\(app?.name ?? arguments["app"]?.string?.brief(50) ?? "-")"]
        if let token = arguments["element_token"]?.string { parts.append(known(token).map { "element=\($0.role) \"\($0.label.brief(60))\"" } ?? "element=unread \(token)") }
        if let x = arguments["x"]?.int, let y = arguments["y"]?.int { parts.append("at=\(x),\(y)") }
        if let text = arguments["text"]?.string ?? arguments["value"]?.string { parts.append("text=\(text.count) chars") }
        let chord = DriverToolNames.chord(call.tool, arguments)
        if chord.contains("+") { parts.append("keys=\(chord.brief(30))") }
        if let path = arguments["path"]?.array?.compactMap(\.string) { parts.append("menu=\(path.joined(separator: " > ").brief(60))") }
        if let urls = arguments["urls"]?.array, !urls.isEmpty { parts.append("urls=\(urls.count)") }
        if call.tool == "right_click" || arguments["button"]?.string == "right" { parts.append("button=right") }
        return parts.joined(separator: " ")
    }

    /// What the approval card says Rick wants to do.
    private static func intent(_ call: (tool: String, arguments: [String: JSONValue]), label: String?, app: String) -> String {
        let arguments = call.arguments
        let control: String
        if let label, !label.isEmpty { control = "\"\(label.brief(50))\"" }
        else if let token = arguments["element_token"]?.string { control = "element \(token)" }
        else { control = "at \(arguments["x"]?.int ?? 0),\(arguments["y"]?.int ?? 0)" }
        switch call.tool {
        case "launch_app": return "launch \(app)"
        case "type_text": return "type \"\((arguments["text"]?.string ?? "").brief(80))\" into \(arguments["element_token"] == nil && arguments["x"] == nil ? "the focused field" : control) in \(app)"
        case "set_value": return "set \(control) to \"\((arguments["value"]?.string ?? "").brief(80))\" in \(app)"
        case "press_key", "hotkey": return "press \(DriverToolNames.chord(call.tool, arguments).uppercased()) in \(app)"
        case "invoke_menu": return "choose menu \((arguments["path"]?.array?.compactMap(\.string) ?? []).joined(separator: " > ").brief(80)) in \(app)"
        case "scroll": return "scroll \(arguments["direction"]?.string ?? "") in \(app)"
        case "set_window_frame", "bring_to_front": return "\(call.tool == "bring_to_front" ? "raise" : "move or resize") a window of \(app)"
        case "drag": return "drag in \(app)"
        default: return "\(call.tool.replacingOccurrences(of: "_", with: " ")) \(call.tool.hasSuffix("click") ? control + " " : "")in \(app)"
        }
    }

    // MARK: Risk

    private typealias Facts = (risk: String?, detail: String, payment: Bool, quits: Bool)

    /// Whether an act is destructive, pays, quits or runs a command, judged from what the driver names: the control's label, a menu path, a chord, the app. A secure field is refused outright.
    private static func risk(_ call: (tool: String, arguments: [String: JSONValue]), label: (role: String, label: String)?, bundleID: String) throws -> Facts {
        let arguments = call.arguments
        let texts = label.map { [$0.label] } ?? []
        var facts: Facts = (nil, "", ComputerSafety.isPayment(texts), ComputerSafety.isQuit(texts))
        let shell = ComputerSafety.isShellApp(bundleID)
        switch call.tool {
        case "click", "double_click", "right_click":
            if ComputerSafety.isDestructive(texts) { facts.risk = label?.label }
            else if ComputerSafety.isGuardedLink(bundleID: bundleID, role: label?.role ?? "") { facts.risk = "link \(label?.label ?? "")" }
        case "type_text", "set_value":
            let text = arguments[call.tool == "type_text" ? "text" : "value"]?.string ?? ""
            guard label?.role.localizedCaseInsensitiveContains("secure") != true else {
                throw DriverRefusal(code: "secure_field", message: "Keyboard input refused: the field is secure. Ask the user to type it themselves.")
            }
            if ComputerSafety.isDestructive(texts) { facts.risk = label?.label }
            if let label, ComputerSafety.isPasswordLike(text: label.label) { facts.risk = "\(label.label) (\(text.count) characters)" }
            if shell, call.tool == "set_value" { facts.risk = facts.risk ?? "text typed into a terminal"; facts.detail = "Keys sent to a terminal can run commands. Exact text:\n\(text)" }
        case "press_key", "hotkey":
            let chord = DriverToolNames.chord(call.tool, arguments)
            facts.quits = facts.quits || ComputerSafety.isQuitChord(chord)
            if risksChord(chord, armed: texts, bundleID: bundleID) { facts.risk = "shortcut \(chord.uppercased())" }
        case "invoke_menu":
            let path = arguments["path"]?.array?.compactMap(\.string) ?? []
            if ComputerSafety.isDestructive(path) || shell { facts.risk = "menu \(path.joined(separator: " > "))" }
            facts.payment = ComputerSafety.isPayment(path)
            facts.quits = ComputerSafety.isQuit(path)
        default: break
        }
        return facts
    }

    /// Whether a chord does more than edit: it quits, deletes by shortcut, or presses Return where Return sends or the focused control is destructive.
    private static func risksChord(_ chord: String, armed: [String], bundleID: String) -> Bool {
        if ComputerSafety.isQuitChord(chord) { return true }
        let parts = Set(chord.uppercased().split(separator: "+").map(String.init))
        if !parts.isDisjoint(with: ["DELETE", "BACKSPACE", "FORWARDDELETE"]) { return ComputerSafety.isShortcut(chord) }
        guard ComputerSafety.activatesFocus(chord) else { return false }
        return ComputerSafety.isDestructive(armed) || (!parts.isDisjoint(with: ["RETURN", "ENTER"]) && (ComputerSafety.isShortcut(chord) || chatApps.contains(bundleID.lowercased())))
    }

    // MARK: System

    static let runningApp: Running = { pid in
        NSRunningApplication(processIdentifier: pid).map { ($0.bundleIdentifier ?? "pid\(pid)", $0.localizedName ?? "pid \(pid)") }
    }

    static let sidebarPanes: @Sendable (pid_t) async -> [String] = { pid in
        (try? await bounded(1.5) { SettingsPane.selectedSidebarIDs(in: SystemComputerAX().application(pid: pid)) }) ?? []
    }

    private static func pid(named name: String) -> pid_t? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == name || $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }?.processIdentifier
    }
}
