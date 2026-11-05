import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import Testing
@testable import RChat
@testable import RComputer

// MARK: Pure pieces

private func row(_ token: String, _ role: String, _ label: String) -> SnapshotRow { SnapshotRow(token: token, role: role, label: label) }

@Test func aRowIsFoundAgainOnlyWhenRoleAndLabelMatchExactly() {
    let old = row("s00000001:3", "AXButton", "Save")
    #expect(rematch(old: old, in: [row("s00000002:9", "AXButton", "SAVE"), row("s00000002:4", "AXButton", "Cancel")]) == .unique(row("s00000002:9", "AXButton", "SAVE")))
    #expect(rematch(old: old, in: [row("s00000002:1", "AXButton", "Save"), row("s00000002:2", "AXButton", "Save")]) == .ambiguous(2))
    #expect(rematch(old: old, in: [row("s00000002:1", "AXMenuItem", "Save")]) == .none, "a different role is a different control")
    #expect(rematch(old: old, in: [row("s00000002:1", "AXButton", "Save As…"), row("s00000002:2", "AXButton", "Save")]) == .unique(row("s00000002:2", "AXButton", "Save")))
    #expect(rematch(old: old, in: [row("s00000002:1", "AXButton", "Save As…")]) == .none)
    #expect(rematch(old: row("s00000001:3", "AXTextArea", ""), in: [row("s00000002:1", "AXTextArea", "")]) == .none, "an unlabelled row has nothing to match on")
    #expect(rematch(old: row("s00000001:3", "AXButton", "Café"), in: [row("s00000002:1", "AXButton", "cafe")]) == .unique(row("s00000002:1", "AXButton", "cafe")))
}

@Test func tokensAreRecognisedByShape() {
    #expect(SnapshotRow.isToken("s0000002a:14") && !SnapshotRow.isToken("Save") && !SnapshotRow.isToken("s0000002:14") && !SnapshotRow.isToken("s0000002a:") && !SnapshotRow.isToken("s000000zz:1"))
}

private func result(_ data: [String: JSONValue], error: Bool = false, text: String = "") -> JSONValue {
    var value: [String: JSONValue] = ["structuredContent": .object(data), "content": .array(text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])])]
    if error { value["isError"] = .bool(true) }
    return .object(value)
}

@Test func anActionReportMapsEffectToVerifiedAndRetry() {
    func line(_ effect: String, delivery: String = "background", approved: Bool = false, read: Bool = false) -> String {
        ActionReport(result(["effect": .string(effect), "route": .string("accessibility"), "delivery": .object(["mode": .string(delivery)])]))
            .line(#"click "Save" [s0000002a:14]"#, read: read, foregroundApproved: approved)
    }
    #expect(line("confirmed") == #"Done: click "Save" [s0000002a:14]. effect=confirmed route=accessibility delivery=background verified=true retry=unsafe"#)
    #expect(line("unverifiable").contains("verified=unknown"))
    #expect(line("suspected_noop").contains("verified=false") && line("partial").contains("verified=false"))
    #expect(line("confirmed", read: true).hasSuffix("retry=safe"))
    #expect(line("confirmed", delivery: "foreground").contains("WARNING"), "foreground without approval is flagged loudly")
    #expect(!line("confirmed", delivery: "foreground", approved: true).contains("WARNING"))
}

@Test func aRefusalSaysNothingWasSentAndWhatToDoNext() {
    let refused = ActionReport(result(["code": .string("window_target_not_found"), "effect": .string("refused"), "hint": .string("No window matches that target now."),
                                       "next_call": .object(["tool": .string("list_windows")])], error: true, text: "No eligible top-level windows"))
    #expect(refused.outcome == .refused)
    #expect(refused.line("click") == "NOT performed: No window matches that target now. Next: call windows.")
    #expect(ActionReport(result(["effect": .string("refused")], error: true)).line("click").hasSuffix("Next: ask the user."))
    let failed = ActionReport(result([:], error: true, text: "boom"))
    #expect(failed.outcome == .failed && failed.line("click").contains("retry=unsafe"))
}

@Test func aRefusalCodeIsReadFromEveryPlaceTheDriverPutsIt() {
    let nested = ActionReport(result(["refusal": .object(["code": .string("stale_element_token"), "message": .string("snapshot superseded")])], error: true))
    #expect(nested.isStale && nested.outcome == .refused && nested.line("click").contains("snapshot superseded"))
    #expect(ActionReport(result(["code": .string("stale_bare_row")], error: true)).isStale)
    #expect(ActionReport(result(["error": .object(["code": .string("invalid_element_token")]), "effect": .string("refused")])).isStale)
    #expect(!ActionReport(result(["code": .string("background_unavailable"), "effect": .string("refused")], error: true)).isStale)
    #expect(CUADesktopDriver.refusalCode(result(["refusal": .object(["code": .string("x")])])) == "x")
}

@Test @MainActor func theDriverIsHeldToItsRealContract() throws {
    #expect(throws: SoftFailure.self) { try CUADesktopDriver.requireSuccess(result(["refusal": .object(["code": .string("stale_element_token")])])) }
    #expect(throws: SoftFailure.self) { try CUADesktopDriver.requireSuccess(result(["effect": .string("confirmed"), "delivery": .object(["mode": .string("foreground")])])) }
    try CUADesktopDriver.requireSuccess(result(["effect": .string("unverifiable"), "delivery": .object(["mode": .string("background")])]))
}

// MARK: Consent

@MainActor private final class ConsentLog {
    var app: [String] = []
    var action: [String] = []
    var sensitive: [String] = []
    var extraSensitive: [String] = []
    var answer = true
    var allowForeground = true
}

@MainActor private func consent(_ prompts: ConsentLog, delay: Duration = .zero) -> AppConsent {
    AppConsent(approveApp: { message in prompts.app.append(message); try? await Task.sleep(for: delay); return message.hasPrefix("Bring") ? prompts.allowForeground : prompts.answer },
               approveAction: { message in prompts.action.append(message); return prompts.answer },
               approveSensitive: { message in prompts.sensitive.append(message); return prompts.answer },
               sensitiveIDs: { prompts.extraSensitive })
}

@Test @MainActor func concurrentFirstUseOfAnAppPromptsOnce() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts, delay: .milliseconds(80))
    async let first: Void = consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click Save")
    async let second: Void = consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "type hi")
    _ = try await (first, second)
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "scroll")
    #expect(prompts.app.count == 1 && prompts.app[0].hasPrefix("Use Alpha?"))
    try await consent.authorizeApp(bundleID: "com.t.beta", appName: "Beta", action: "click")
    #expect(prompts.app.count == 2)
}

@Test @MainActor func destructiveActionsAlwaysAskAndForegroundIsNeverRemembered() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts)
    try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
    try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
    #expect(prompts.action.count == 2 && prompts.app.isEmpty)
    try await consent.authorizeForeground(app: "Alpha", action: "click Save")
    try await consent.authorizeForeground(app: "Alpha", action: "click Save")
    #expect(prompts.app.count == 2 && prompts.app.allSatisfy { $0.hasPrefix("Bring Alpha to the front?") })
}

@Test @MainActor func aSensitiveAppAsksOnEveryCallAndNeverThroughTheRememberedAppOrActionPrompts() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts)
    for _ in 0..<2 { try await consent.authorizeApp(bundleID: "com.1password.1password", appName: "1Password", action: "click Copy") }
    try await consent.authorize(bundleID: "com.1password.1password", appName: "1Password", action: "click Delete", destructiveTarget: "Delete")
    #expect(prompts.sensitive.count == 3 && prompts.app.isEmpty && prompts.action.isEmpty)
    #expect(prompts.sensitive.allSatisfy { $0.hasPrefix("Sensitive app: 1Password\n") } && prompts.sensitive[2].contains("(target: Delete)"))
    #expect(!consent.isAllowed("com.1password.1password"))
    prompts.answer = false
    await #expect(throws: ChatError.self) { try await consent.authorizeApp(bundleID: "com.1password.1password", appName: "1Password", action: "click") }
}

@Test @MainActor func theSettingsListMakesAnyAppSensitiveAtOnce() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts)
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
    #expect(prompts.sensitive.isEmpty && prompts.app.count == 1)
    prompts.extraSensitive = ["COM.T.ALPHA"]
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
    #expect(prompts.sensitive.count == 1 && prompts.app.count == 1)
}

@Test @MainActor func systemSettingsAsksOnlyWhileAPrivacyPaneIsShown() async throws {
    let settings = RunningApp(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 103)
    for (title, asks) in [("Privacy & Security", true), ("Accessibility", true), ("Wi-Fi", false), ("Doc", false)] {
        let world = World(saveButton)
        await world.setWindowTitle(title)
        let prompts = ConsentLog()
        let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [settings] }, probe: { _, _ in FieldFacts(textual: true) })
        _ = try await control.execute(ComputerAction(operation: "click", app: "com.apple.systempreferences", target: "Save"))
        #expect(prompts.sensitive.count == (asks ? 1 : 0), "\(title)")
        #expect(prompts.sensitive.first?.hasPrefix("Sensitive app: System Settings, \(title)\n") ?? !asks, "\(title)")
        #expect(prompts.app.count == 1)
    }
}

@Test @MainActor func systemSettingsAsksForAPrivacySectionWhateverItsTitleSays() async throws {
    let settings = RunningApp(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 103)
    for (title, sidebar, asks) in [("Datenschutz & Sicherheit", "com.apple.settings.privacyAndSecurity", true), ("WLAN", "com.apple.settings.wifi", false), ("Privacy & Security", "", true), ("WLAN", "", false)] {
        let world = World(saveButton)
        await world.setWindowTitle(title)
        let prompts = ConsentLog()
        let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [settings] }, probe: { _, _ in FieldFacts(textual: true) },
                                 panes: { _ in sidebar.isEmpty ? [] : [sidebar] })
        _ = try await control.execute(ComputerAction(operation: "click", app: "com.apple.systempreferences", target: "Save"))
        #expect(prompts.sensitive.count == (asks ? 1 : 0), "\(title) \(sidebar)")
    }
}

@Test @MainActor func aDeniedSensitiveActionSendsNothingToTheDriver() async throws {
    let password = RunningApp(name: "1Password", bundleID: "com.1password.1password", pid: 104)
    let world = World(saveButton)
    let prompts = ConsentLog()
    prompts.answer = false
    let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [password] }, probe: { _, _ in FieldFacts(textual: true) })
    let reply = try await control.execute(ComputerAction(operation: "click", app: "com.1password.1password", target: "Save"))
    #expect(prompts.sensitive.count == 1 && prompts.app.isEmpty)
    #expect(await !world.tools.contains("click"), "\(reply)")
}

@Test @MainActor func aDenialOnlyDeniesThatRequest() async throws {
    let prompts = ConsentLog()
    prompts.answer = false
    let consent = consent(prompts)
    do { try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click"); Issue.record("A denial must throw") } catch { #expect(error is ChatError) }
    do { try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete"); Issue.record("A denial must throw") } catch { #expect(error is ChatError) }
    #expect(!consent.isAllowed("com.t.alpha"))
    prompts.answer = true
    try await consent.authorizeApp(bundleID: "com.t.beta", appName: "Beta", action: "click")
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
    #expect(consent.isAllowed("com.t.beta") && consent.isAllowed("com.t.alpha"))
    #expect(prompts.app.count == 3 && prompts.action.count == 1)
}

// MARK: One driver, several apps

private actor World: CUACalling {
    struct Node { let role: String; let label: String; var parent: Int? = nil }
    var nodes: [Node]
    var log: [(tool: String, args: [String: JSONValue])] = []
    var peak = 0
    var peakPerPid = 0
    var override: (@Sendable (String, [String: JSONValue]) -> JSONValue?)?
    private var snapshot = 0
    private var active: [Int: Int] = [:]
    private var views: [Int: String] = [:]
    private var extraWindow = false
    private var opensWindow = false
    private var lastID: [Int: String] = [:]
    var diffText: String?
    var windowTitle = "Doc"
    private var truncated = false
    private var withImage = false
    private var tookFocus = false

    init(_ nodes: [Node]) { self.nodes = nodes }
    func setNodes(_ value: [Node]) { nodes = value }
    func truncate() { truncated = true }
    func capturesScreenshots() { withImage = true }
    func launchTakesFocus() { tookFocus = true }
    func close() async {}
    func setOverride(_ value: @escaping @Sendable (String, [String: JSONValue]) -> JSONValue?) { override = value }
    func resetPeaks() { peak = 0; peakPerPid = 0 }
    func opensSecondWindowOnAction() { opensWindow = true }
    func setDiff(_ text: String) { diffText = text }
    func setWindowTitle(_ title: String) { windowTitle = title }
    func calls(_ tool: String) -> [[String: JSONValue]] { log.filter { $0.tool == tool }.map(\.args) }
    var tools: [String] { log.map(\.tool) }

    private static func pid(_ args: [String: JSONValue]) -> Int {
        args["pid"]?.integer ?? args["session"]?.string.flatMap { Int($0.split(separator: "-").last ?? "") } ?? 0
    }
    private func ok(_ data: [String: JSONValue]) -> JSONValue { .object(["structuredContent": .object(data), "content": .array([])]) }
    static func refusal(_ code: String, hint: String = "refused by the fixture") -> JSONValue {
        .object(["isError": .bool(true), "structuredContent": .object(["code": .string(code), "effect": .string("refused"), "hint": .string(hint)]), "content": .array([])])
    }

    /// 400x300 pixels for an 800x600 window, so a pixel is two points.
    static let screenshot: String = {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return (data as Data).base64EncodedString()
    }()

    func call(_ name: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        log.append((name, args))
        let pid = Self.pid(args)
        func number(_ value: Int) -> JSONValue { .number(Double(value)) }
        func window(_ id: Int, _ title: String) -> JSONValue {
            .object(["window_id": number(id), "pid": number(pid), "title": .string(title), "layer": number(0), "is_on_screen": .bool(true),
                     "bounds": .object(["x": number(0), "y": number(0), "width": number(800), "height": number(600)])])
        }
        switch name {
        case "list_windows":
            return ok(["windows": .array([window(11, windowTitle)] + (extraWindow ? [window(12, "Save")] : []))])
        case "get_window_state":
            snapshot += 1
            let id = String(format: "s%08x", snapshot)
            let query = args["query"]?.string?.lowercased() ?? ""
            let view = "\(query)|\(args["max_elements"]?.integer ?? 0)"
            let since = args["since"] == .string("latest")
            // Driver 0.38.0 cannot return a diff in elements form.
            if since, args["tree_format"] == .string("elements") { return .object(["isError": .bool(true), "structuredContent": .object(["code": .string("typed_output_mismatch")])]) }
            var data: [String: JSONValue] = ["snapshot_id": .string(id), "pid": number(pid), "window_id": number(11), "truncated": .bool(truncated)]
            if since, views[pid] == view, diffText == nil {
                data["since_status"] = .string("no_change"); data["since"] = .string(lastID[pid] ?? ""); data["tree_diff"] = .string("no change since the last read")
            } else if since, views[pid] == view, let diffText {
                data["since_status"] = .string("diff"); data["since"] = .string(lastID[pid] ?? ""); data["tree_diff"] = .string(diffText)
            } else {
                if since { data["since_status"] = .string("view_changed") }
                var keep = Set<Int>()
                for (index, node) in nodes.enumerated() where query.isEmpty || node.label.lowercased().contains(query) {
                    var at: Int? = index
                    while let current = at, keep.insert(current).inserted { at = nodes[current].parent }
                }
                if !since {
                    data["elements"] = .array(keep.sorted().map { index in
                        var element: [String: JSONValue] = ["element_token": .string("\(id):\(index)"), "element_index": number(index), "role": .string(nodes[index].role), "label": .string(nodes[index].label),
                                                           "frame": .object(["x": number(10), "y": number(10 + 40 * index), "width": number(100), "height": number(30)])]
                        if let parent = nodes[index].parent { element["parent_index"] = number(parent) }
                        return .object(element)
                    })
                }
            }
            views[pid] = view; lastID[pid] = id
            if withImage, args["include_screenshot"] == .bool(true) {
                data["capture_id"] = .string("cap1")
                return .object(["structuredContent": .object(data), "content": .array([.object(["type": .string("image"), "data": .string(World.screenshot)])])])
            }
            return ok(data)
        case "launch_app":
            var launched: [String: JSONValue] = ["pid": number(301), "name": .string("Gamma"), "bundle_id": args["bundle_id"] ?? .string("x"), "windows": .array([])]
            if tookFocus { launched["self_activation_suppressed"] = .bool(false) }
            return ok(launched)
        case "click", "type_text", "set_value", "press_key", "hotkey", "scroll", "drag", "invoke_menu", "verify_state":
            active[pid, default: 0] += 1
            peak = max(peak, active.values.reduce(0, +)); peakPerPid = max(peakPerPid, active[pid] ?? 0)
            try? await Task.sleep(for: .milliseconds(60))
            active[pid, default: 1] -= 1
            if opensWindow { extraWindow = true }
            if let override, let custom = override(name, args) { return custom }
            return ok(["effect": .string("confirmed"), "route": .string("accessibility"), "delivery": .object(["mode": .string("background")]), "status": .string("satisfied")])
        default: return .object(["isError": .bool(true)])
        }
    }
}

private let alpha = RunningApp(name: "Alpha", bundleID: "com.t.alpha", pid: 101)
private let beta = RunningApp(name: "Beta", bundleID: "com.t.beta", pid: 102)

@MainActor private func rig(_ world: World, prompts: ConsentLog = ConsentLog(), facts: FieldFacts = FieldFacts(textual: true), probe: AppControl.Probe? = nil) -> AppControl {
    AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(),
               running: { [alpha, beta] }, probe: probe ?? { _, _ in facts })
}

/// What the probe was asked: the screen point, or nil for the focused field.
private final class Probed: Sendable {
    private let asked = OSAllocatedUnfairLock(initialState: [CGPoint?]())
    var points: [CGPoint?] { asked.withLock { $0 } }
    func probe(_ answer: @escaping @Sendable (CGPoint?) -> FieldFacts?) -> AppControl.Probe {
        { _, point in self.asked.withLock { $0.append(point) }; return answer(point) }
    }
}

private let saveButton = [World.Node(role: "AXButton", label: "Save"), World.Node(role: "AXTextArea", label: "Body")]

@Test @MainActor func aReadOnlyTurnRefusesEveryChangeAndSendsNothingToTheDriver() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    let read = ReadOnlyComputerTool(control: { control })
    for operation in ["click", "type", "set", "key", "menu", "scroll", "drag", "launch"] {
        let output = try await read.call(arguments: ComputerAction(operation: operation, app: "com.t.alpha", target: "Save", text: "wrong"))
        #expect(output.contains("read_only_boundary"))
    }
    let meter = WorkerToolBudget()
    meter.readOnly = true
    let worker = WorkerTool(base: ComputerTool(control: control), budget: meter)
    #expect(try await worker.call(arguments: ComputerAction(operation: "click", app: "com.t.alpha", target: "Save")).contains("read_only_boundary"))
    let sent = await world.tools
    #expect(sent.isEmpty && prompts.app.isEmpty && prompts.action.isEmpty)
    #expect(try await read.call(arguments: ComputerAction(operation: "look", app: "com.t.alpha", target: "Save")).contains("Save"))
}

@Test @MainActor func twoAppsRunTogetherWhileOneAppIsServedInTurn() async throws {
    let world = World(saveButton)
    let control = rig(world)
    for app in ["com.t.alpha", "com.t.beta"] { _ = try await control.execute(ComputerAction(operation: "look", app: app, target: "Save")) }
    async let a = control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    async let b = control.execute(ComputerAction(operation: "click", app: "com.t.beta", target: "Save"))
    let (first, second) = try await (a, b)
    #expect(first.hasPrefix("Done: click") && second.hasPrefix("Done: click"))
    #expect(await world.peak == 2, "different apps overlap")
    await world.resetPeaks()
    async let c = control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    async let d = control.execute(ComputerAction(operation: "type", app: "com.t.alpha", target: "Body", text: "hi"))
    _ = try await (c, d)
    let peaks = (await world.peak, await world.peakPerPid)
    #expect(peaks == (1, 1), "one app is served one call at a time")
}

@Test @MainActor func everyAppKeepsOneSessionAndNoTwoShareOne() async throws {
    let world = World(saveButton)
    let control = rig(world)
    for app in ["com.t.alpha", "com.t.beta", "com.t.alpha"] {
        _ = try await control.execute(ComputerAction(operation: "look", app: app))
        _ = try await control.execute(ComputerAction(operation: "click", app: app, target: "Save"))
    }
    let log = await world.log
    let sessions = Dictionary(grouping: log.compactMap { entry in entry.args["session"]?.string.map { (entry.args["pid"]?.integer ?? Int($0.split(separator: "-").last ?? "") ?? 0, $0) } }, by: \.0).mapValues { Set($0.map(\.1)) }
    #expect(sessions[101] == ["rick-alpha-101"] && sessions[102] == ["rick-beta-102"])
    #expect(AppControl.session(bundleID: "com.apple.TextEdit", pid: 7) == "rick-TextEdit-7")
    control.finish()
    for _ in 0..<200 where !(await world.tools.contains("end_session")) { await Task.yield() }
    let ended = Set(await world.calls("end_session").compactMap { $0["session"]?.string })
    #expect(ended == ["rick-alpha-101", "rick-beta-102"], "finishing ends every session it opened")
}

@Test @MainActor func nothingGoesForegroundWithoutApproval() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let plain = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    #expect(plain.hasPrefix("Done: click"))
    let sent = await world.log.compactMap { $0.args["delivery_mode"]?.string }
    #expect(!sent.isEmpty && sent.allSatisfy { $0 == "background" })

    let denying = ConsentLog()
    denying.allowForeground = false
    let strict = rig(world, prompts: denying)
    _ = try await strict.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let refused = try await strict.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save", foreground: true))
    #expect(denying.app.count == 2 && denying.app[1].hasPrefix("Bring Alpha to the front?") && refused.hasPrefix("NOT performed"))
    #expect(await !world.log.contains { $0.args["delivery_mode"] == .string("foreground") })

    let allowed = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save", foreground: true))
    #expect(allowed.hasPrefix("Done: click") && prompts.app.last?.hasPrefix("Bring Alpha to the front?") == true)
    #expect(await world.log.contains { $0.args["delivery_mode"] == .string("foreground") })
}

@Test @MainActor func launchUsesTheDriversLaunchAndItsOwnSession() async throws {
    let world = World(saveButton)
    let reply = try await rig(world).execute(ComputerAction(operation: "launch", app: "com.t.gamma"))
    let launches = await world.calls("launch_app")
    #expect(launches.count == 1 && launches[0]["bundle_id"] == .string("com.t.gamma") && launches[0]["session"]?.string?.hasPrefix("rick-gamma-") == true)
    #expect(reply.contains("launched Gamma (pid 301) in the background"))
    #expect(await !world.tools.contains("click"))
}

@Test @MainActor func aMenuTriesTheShortcutThenTheDriversMenuCallAndOnlyThenTheForeground() async throws {
    let world = World([])
    let counter = Counter()
    await world.setOverride { tool, _ in
        tool == "hotkey" || (tool == "invoke_menu" && counter.next() <= 2) ? World.refusal("background_unavailable", hint: "menu item is disabled in the background") : nil
    }
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    let background = try await control.execute(ComputerAction(operation: "menu", app: "com.t.alpha", target: "cmd+s", text: "File > Save"))
    #expect(background.hasPrefix("NOT performed") && background.contains("foreground=true") && background.contains("shortcut: ") && background.contains("menu: "))
    #expect(await world.tools.filter { ["click", "hotkey", "invoke_menu", "get_window_state"].contains($0) } == ["hotkey", "invoke_menu"], "no foreground call, and no window read to find a menu item")
    #expect(!prompts.app.contains { $0.hasPrefix("Bring Alpha to the front?") })

    let forced = try await control.execute(ComputerAction(operation: "menu", app: "com.t.alpha", target: "cmd+s", text: "File > Save", foreground: true))
    #expect(forced.hasPrefix("Done: menu File > Save in the foreground") && prompts.app.last?.hasPrefix("Bring Alpha to the front?") == true)
    #expect(await world.tools.filter { ["hotkey", "invoke_menu"].contains($0) } == ["hotkey", "invoke_menu", "hotkey", "invoke_menu", "invoke_menu"])
    #expect(await world.calls("invoke_menu")[0]["path"] == .array([.string("File"), .string("Save")]))
}

@Test @MainActor func aMenuWithoutAShortcutIsChosenInTheBackgroundThroughTheDriver() async throws {
    let world = World([])
    let prompts = ConsentLog()
    let done = try await rig(world, prompts: prompts).execute(ComputerAction(operation: "menu", app: "com.t.alpha", text: "File > New"))
    #expect(done.hasPrefix("Done: menu File > New. ") && !done.contains("foreground"))
    let calls = await world.calls("invoke_menu")
    #expect(calls.count == 1 && calls[0]["path"] == .array([.string("File"), .string("New")]) && calls[0]["pid"] == .number(101) && calls[0]["window_id"] == .number(11))
    #expect(await !world.tools.contains("hotkey") && !prompts.app.contains { $0.hasPrefix("Bring Alpha to the front?") })
}

@Test @MainActor func aMenuShortcutGoesOutAsAHotkeyWithNoElementTarget() async throws {
    let world = World([])
    let done = try await rig(world).execute(ComputerAction(operation: "menu", app: "com.t.alpha", target: "cmd+n", text: "File > New"))
    #expect(done.hasPrefix("Done: menu File > New by shortcut cmd+n"))
    let keys = await world.calls("hotkey")
    #expect(keys.count == 1 && keys[0]["keys"] == .array([.string("cmd"), .string("n")]) && keys[0]["element_token"] == nil)
    #expect(keys[0]["pid"] == .number(101) && keys[0]["window_id"] == .number(11) && keys[0]["delivery_mode"] == .string("background"))
    #expect(await !world.tools.contains("invoke_menu"))
}

@Test @MainActor func aStaleTokenIsRematchedOnceAndNeverResentWhenAmbiguous() async throws {
    let world = World([World.Node(role: "AXButton", label: "Save")])
    let counter = Counter()
    await world.setOverride { tool, _ in tool == "click" && counter.next() == 1 ? .object(["isError": .bool(true), "structuredContent": .object(["refusal": .object(["code": .string("stale_element_token"), "message": .string("old")])])]) : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha", target: "Save"))
    let healed = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    let resent = await world.calls("click").count
    #expect(healed.hasPrefix("Done: click") && resent == 2, "one narrow look, one resend")

    let ambiguous = World([World.Node(role: "AXButton", label: "Save"), World.Node(role: "AXButton", label: "Save")])
    await ambiguous.setOverride { tool, _ in tool == "click" ? World.refusal("stale_element_token") : nil }
    let other = rig(ambiguous)
    _ = try await other.execute(ComputerAction(operation: "look", app: "com.t.alpha", target: "Save"))
    let reply = try await other.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "s00000001:0"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("matches 2 rows"))
    let sentClicks = await ambiguous.calls("click").count
    #expect(sentClicks == 1, "the refused click was the only one: an ambiguous match is never acted on")
}

private final class Counter: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)
    func next() -> Int { value.withLock { $0 += 1; return $0 } }
}

@Test @MainActor func destructiveSecureAndDeniedActionsDoNotRun() async throws {
    let world = World([World.Node(role: "AXButton", label: "Delete Account"), World.Node(role: "AXTextField", label: "Name")])
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let done = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Delete Account"))
    #expect(done.hasPrefix("Done: click") && prompts.action.count == 1, "a destructive label asks every time")
    prompts.answer = false
    let denied = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Delete Account"))
    #expect(denied.hasPrefix("NOT performed"))
    let after = try await control.execute(ComputerAction(operation: "type", app: "com.t.alpha", target: "Name", text: "x"))
    #expect(!after.hasPrefix("NOT performed"), "a declined delete does not block the approved app")

    let secure = rig(world, facts: FieldFacts(secure: true, textual: true))
    _ = try await secure.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let typed = try await secure.execute(ComputerAction(operation: "type", app: "com.t.alpha", target: "Name", text: "hunter2"))
    #expect(typed.hasPrefix("NOT performed") && typed.contains("secure"))
    #expect(await world.calls("type_text").count == 1, "only the non-secure field was typed into")
}

@Test @MainActor func anActReportsWhatChangedAndAnyNewWindow() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha", target: "Save"))
    await world.opensSecondWindowOnAction()
    let reply = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    #expect(reply.contains("\nChanged (rows matching \"Save\"): nothing changed in these rows; new window \"Save\" (id 12)."))
    let wide = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha", window: 11))
    #expect(wide.contains("s") && wide.contains("| button | Save"))
}

@Test @MainActor func requestsUseTheDriversRealArgumentNames() throws {
    func request(_ op: AppControl.Op, _ action: ComputerAction, token: String? = "s0000002a:14", capture: String? = "c1", foreground: Bool = false) throws -> AppControl.Call {
        try AppControl.request(op, action, token: token, pid: 5, window: 11, session: "rick-a-5", capture: capture, foreground: foreground)
    }
    #expect(try request(.click, ComputerAction(operation: "click")).args["element_token"] == .string("s0000002a:14"))
    let pixel = try request(.click, ComputerAction(operation: "click", x: 10, y: 20), token: nil)
    #expect(pixel.args["capture_id"] == .string("c1") && pixel.args["pid"] == .number(5) && pixel.args["window_id"] == .number(11))
    #expect(try request(.key, ComputerAction(operation: "key", text: "cmd+s"), token: nil).tool == "hotkey")
    #expect(try request(.key, ComputerAction(operation: "key", text: "cmd+s"), token: nil).args["keys"] == .array([.string("cmd"), .string("s")]))
    #expect(try request(.key, ComputerAction(operation: "key", text: "return"), token: nil).tool == "press_key")
    #expect(try request(.set, ComputerAction(operation: "set", text: "v")).tool == "set_value")
    #expect(try request(.type, ComputerAction(operation: "type", text: "hi")).args["delivery_mode"] == .string("background"))
    #expect(try request(.type, ComputerAction(operation: "type", text: "hi"), foreground: true).args["delivery_mode"] == .string("foreground"))
    #expect(throws: NotPerformed.self) { try request(.click, ComputerAction(operation: "click", x: 1, y: 1), token: nil, capture: nil) }
    #expect(throws: NotPerformed.self) { try request(.type, ComputerAction(operation: "type", text: "a\nb")) }
    #expect(throws: NotPerformed.self) { try request(.scroll, ComputerAction(operation: "scroll", text: "sideways")) }
}

@Test func aDiffIsParsedAndCarriesUnchangedRowsOverToTheNewSnapshot() {
    let text = """
    since s0000000a: 1 added, 1 changed, 1 removed. Use element_tokens s0000000b:N for + and ~ rows and unchanged rows; - ids are from s0000000a.
    + [31] AXButton "Save" [actions=[press]]
    ~ [10] AXTextArea = "rick test!" [id=First Text View]
    - [7] AXButton "Old"
    """
    let diff = RowDiff(text: text, snapshot: "s0000000b")
    #expect(diff.added == [SnapshotRow(token: "s0000000b:31", role: "AXButton", label: "Save", index: 31)])
    #expect(diff.changed.first?.value == "rick test!" && diff.changed.first?.index == 10 && diff.removed == [7] && !diff.reindexed)
    let frame = CGRect(x: 1, y: 2, width: 3, height: 4)
    let base = LookSnapshot(id: "s0000000a", window: 11, rows: [
        SnapshotRow(token: "s0000000a:10", role: "AXTextArea", label: "First Text View", frame: frame, index: 10), SnapshotRow(token: "s0000000a:7", role: "AXButton", label: "Old", index: 7),
        SnapshotRow(token: "s0000000a:3", role: "AXButton", label: "Cancel", index: 3)], partial: false)
    let next = base.promoted(to: "s0000000b", by: diff)
    #expect(next?.rows.map(\.token) == ["s0000000b:10", "s0000000b:3", "s0000000b:31"])
    #expect(next?.rows.first?.label == "First Text View" && next?.rows.first?.value == "rick test!" && next?.rows.first?.frame == frame)
    #expect(base.promoted(to: "s0000000b", by: RowDiff(text: "reindexed: 3 rows moved\n+ [1] AXButton \"X\"", snapshot: "s0000000b")) == nil, "after a reindex no token is carried over")
}

@Test @MainActor func aTokenFromTheLastLookSurvivesTheDiffReadAfterAnAct() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let first = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "s00000001:0"))
    let second = try await control.execute(ComputerAction(operation: "type", app: "com.t.alpha", target: "s00000001:1", text: "hi"))
    #expect(first.hasPrefix("Done: click") && second.hasPrefix("Done: type"))
    let clicked = await world.calls("click"), typed = await world.calls("type_text")
    #expect(clicked[0]["element_token"] == .string("s00000001:0"))
    #expect(typed[0]["element_token"] == .string("s00000002:1"), "the old token was carried to the snapshot the diff read made")
    #expect(await world.calls("get_window_state").filter { $0["query"] != nil }.isEmpty, "no narrow look was needed")
}

@Test @MainActor func theDiffReadIsNeverAskedForInElementsForm() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    #expect(reply.contains("Changed: nothing changed in these rows"))
    let diffs = await world.calls("get_window_state").filter { $0["since"] != nil }
    #expect(!diffs.isEmpty && diffs.allSatisfy { $0["tree_format"] == nil })
    await world.setDiff("since s00000002: 0 added, 1 changed, 0 removed.\n~ [1] AXTextArea = \"hello\"")
    let typed = try await control.execute(ComputerAction(operation: "type", app: "com.t.alpha", target: "Body", text: "hello"))
    #expect(typed.contains("1 rows differ") && typed.contains("~ [1] AXTextArea"))
}

// MARK: Input checks

private let menuNodes = [World.Node(role: "AXMenuBarItem", label: "File"), World.Node(role: "AXMenuItem", label: "Save", parent: 0)]

@Test @MainActor func aMenuShortcutFallbackGetsTheChecksOfAKeyPress() async throws {
    let world = World(menuNodes)
    await world.setOverride { tool, _ in tool == "invoke_menu" ? World.refusal("background_unavailable") : nil }
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    let sent = try await control.execute(ComputerAction(operation: "menu", app: "com.t.alpha", target: "cmd+delete", text: "File > Save"))
    #expect(sent.hasPrefix("Done: menu File > Save by shortcut") && prompts.action.count == 1 && prompts.action[0].contains("shortcut CMD+DELETE"))
    prompts.answer = false
    let refused = try await control.execute(ComputerAction(operation: "menu", app: "com.t.alpha", target: "cmd+delete", text: "File > Save"))
    #expect(refused.hasPrefix("NOT performed") && prompts.action.count == 2)
    #expect(await world.calls("hotkey").count == 1, "the declined shortcut was not sent")

    let secure = rig(world, probe: { _, _ in FieldFacts(secure: true) })
    let blocked = try await secure.execute(ComputerAction(operation: "menu", app: "com.t.alpha", target: "cmd+s", text: "File > Save"))
    #expect(blocked.hasPrefix("NOT performed") && blocked.contains("shortcut: Keyboard input refused"))
    #expect(await world.calls("hotkey").count == 1)
}

@Test @MainActor func returnAsksWhereItWouldSendOrSubmit() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let sent = try await rig(world, prompts: prompts).execute(ComputerAction(operation: "key", app: "com.t.alpha", text: "return"))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("shortcut RETURN") && sent.hasPrefix("Done: press"))
    let quiet = ConsentLog()
    _ = try await rig(world, prompts: quiet, facts: FieldFacts()).execute(ComputerAction(operation: "key", app: "com.t.alpha", text: "return"))
    #expect(quiet.action.isEmpty, "Return outside a text field and a destructive default button needs no prompt")
    #expect(await world.calls("press_key").count == 2)
}

@Test @MainActor func aKeyWithATokenChecksTheElementTheDriverFocusesFirst() async throws {
    let world = World([World.Node(role: "AXTextField", label: "Code")])
    let probed = Probed()
    let control = rig(world, probe: probed.probe { $0 == nil ? FieldFacts(textual: true) : FieldFacts(secure: true, textual: true) })
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: "key", app: "com.t.alpha", target: "s00000001:0", text: "a"))
    #expect(reply.hasPrefix("NOT performed") && probed.points == [CGPoint(x: 60, y: 25)])
    #expect(await world.calls("press_key").isEmpty)
}

@Test @MainActor func aPixelTypeIsCheckedAtTheClickedPoint() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let probed = Probed()
    let control = rig(world, probe: probed.probe { _ in FieldFacts(secure: true, textual: true) })
    let early = try await control.execute(ComputerAction(operation: "type", app: "com.t.alpha", text: "hi", x: 100, y: 50))
    #expect(early.hasPrefix("NOT performed") && early.contains("screenshot") && probed.points.isEmpty)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha", pixels: true))
    let reply = try await control.execute(ComputerAction(operation: "type", app: "com.t.alpha", text: "hi", x: 100, y: 50))
    #expect(reply.hasPrefix("NOT performed") && probed.points == [CGPoint(x: 200, y: 100)])
    #expect(await world.calls("type_text").isEmpty)
}

@Test @MainActor func typingWithoutATargetNeedsATextFieldInFocus() async throws {
    let world = World(saveButton)
    let reply = try await rig(world, facts: FieldFacts()).execute(ComputerAction(operation: "type", app: "com.t.alpha", text: "hi"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("not a text field"))
    let typed = try await rig(world).execute(ComputerAction(operation: "type", app: "com.t.alpha", text: "hi"))
    #expect(typed.hasPrefix("Done: type"))
    #expect(await world.calls("type_text").count == 1)
}

@Test @MainActor func aSecureRowIsRefusedWhateverTheProbeSays() async throws {
    let world = World([World.Node(role: "AXSecureTextField", label: "Code")])
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    for (op, text) in [("set", "1234"), ("type", "1234"), ("key", "a")] {
        let reply = try await control.execute(ComputerAction(operation: op, app: "com.t.alpha", target: "s00000001:0", text: text))
        #expect(reply.hasPrefix("NOT performed") && reply.contains("secure"), "\(op)")
    }
    #expect(await world.calls("set_value").isEmpty)
    #expect(await world.calls("type_text").isEmpty)
    #expect(await world.calls("press_key").isEmpty)
}

@Test @MainActor func anEmbeddedTerminalIsGatedLikeATerminalApp() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts, facts: FieldFacts(textual: true, terminal: true))
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: "type", app: "com.t.alpha", target: "Body", text: "ls -la"))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("Exact text:\nls -la"))
    #expect(ComputerSafety.isShellInput(bundleID: "com.t.editor", node: UINode(role: "AXTextArea", title: "Terminal")))
}

// MARK: Rematching

@Test @MainActor func aLookAlikeAtTheSameIndexIsNeverClicked() async throws {
    let world = World([World.Node(role: "AXButton", label: "Reply"), World.Node(role: "AXButton", label: "Other")])
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    await world.setDiff("since s00000001: 0 added, 1 changed, 0 removed.\n~ [0] AXButton \"Reply All\"")
    _ = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Other"))
    await world.setNodes([World.Node(role: "AXButton", label: "Reply All"), World.Node(role: "AXButton", label: "Other")])
    let reply = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "s00000001:0"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("no longer in the window"))
    #expect(await world.calls("click").count == 1, "only the click on Other was sent")
}

@Test @MainActor func aNarrowReadWalksEnoughNodesAndACutShortReadIsNeverUnique() async throws {
    let world = World([World.Node(role: "AXButton", label: "Save")])
    let counter = Counter()
    await world.setOverride { tool, _ in tool == "click" && counter.next() == 1 ? World.refusal("stale_element_token") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha", target: "Save", amount: 5))
    #expect(await world.calls("get_window_state").allSatisfy { ($0["max_elements"]?.integer ?? 0) >= 250 }, "the driver counts nodes before it filters by query")
    await world.truncate()
    let reply = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("too large"))
    #expect(await world.calls("click").count == 1)
}

// MARK: Reports

@Test func onlyAnErrorThatSentNothingIsReportedAsNotPerformed() {
    let unknown = ActionReport(result(["code": .string("tool_output_invalid"), "execution_state": .string("unknown")], error: true, text: "the tool may have executed"))
    #expect(unknown.outcome == .failed && unknown.line("click").hasPrefix("Failed:") && unknown.line("click").contains("retry=unsafe"))
    #expect(ActionReport(result(["code": .string("delivery_failed")], error: true)).outcome == .failed)
    #expect(ActionReport(result(["code": .string("window_target_not_found")], error: true)).outcome == .refused)
    #expect(ActionReport(result(["refusal": .object(["code": .string("anything")])], error: true)).outcome == .refused)
}

@Test @MainActor func aDeadDriverIsReportedAsEndedNotAsLookAgain() async throws {
    let ended = SoftFailure("Background computer session ended. Start a new turn.")
    #expect(AppControl.render(ended) == "NOT performed: Background computer session ended. Start a new turn. Next: tell the user computer control ended.")
    #expect(AppControl.render(SoftFailure("The computer driver exited. No action was retried.")).hasSuffix("Next: tell the user computer control ended."))
    #expect(AppControl.render(SoftFailure("connection closed. It may have partially completed; look before repeating.")).hasSuffix("Next: look again, or ask the user."))

    let dying = Dying(base: World(saveButton))
    let control = AppControl(client: dying, consent: consent(ConsentLog()), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) })
    _ = try await control.execute(ComputerAction(operation: "look", app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: "click", app: "com.t.alpha", target: "Save"))
    #expect(reply.hasPrefix("NOT performed") && reply.hasSuffix("Next: tell the user computer control ended."))
}

private struct Dying: CUACalling {
    let base: World
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        if name == "click" { throw SoftFailure("Background computer session ended. Start a new turn.") }
        return try await base.call(name, arguments)
    }
    func close() async {}
}

@Test @MainActor func launchSaysWhenTheAppTookFocus() async throws {
    let world = World(saveButton)
    await world.launchTakesFocus()
    let reply = try await rig(world).execute(ComputerAction(operation: "launch", app: "com.t.gamma"))
    #expect(reply.contains("launched Gamma (pid 301) but it took focus") && !reply.contains("in the background"))
}

// MARK: Consent and cleanup

@Test @MainActor func cancellingTheCallerWhoAskedDoesNotDenyTheTaskOrFailTheWaiters() async throws {
    let asked = Counter()
    let consent = AppConsent(approveApp: { _ in
        if asked.next() > 1 { return true }
        do { try await Task.sleep(for: .seconds(30)); return true } catch { return false }
    }, approveAction: { _ in true })
    let first = Task { try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click") }
    await Task.yield()
    let waiter = Task { try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "type") }
    await Task.yield()
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    try await waiter.value
    #expect(consent.isAllowed("com.t.alpha"))
    #expect(asked.next() == 3, "the waiter asked again instead of inheriting the cancelled answer")
}
