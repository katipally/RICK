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
    #expect(line("confirmed") == #"Done: click "Save" [s0000002a:14]. effect=verified route=accessibility delivery=background verified=true retry=unsafe"#)
    #expect(line("unverifiable").contains("verified=unknown"))
    #expect(line("suspected_noop").contains("verified=false") && line("partial").contains("verified=false"))
    #expect(line("confirmed", read: true).hasSuffix("retry=safe"))
    #expect(line("confirmed", delivery: "foreground").contains("WARNING"), "foreground without approval is flagged loudly")
    #expect(!line("confirmed", delivery: "foreground", approved: true).contains("WARNING"))
}

@Test func aTextPastedThroughTheClipboardSaysSoInTheLine() {
    func line(_ extra: [String: JSONValue]) -> String {
        ActionReport(result(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string("foreground")])].merging(extra) { $1 }))
            .line(#"type "Address and search bar" [s00000013:4]"#, foregroundApproved: true, route: "real")
    }
    #expect(line(["pasted": .bool(true)]).contains("route=real via=cgevent delivery=foreground+paste verified=unknown"))
    #expect(line([:]).contains("route=real via=cgevent delivery=foreground verified=unknown"))
}

@Test func aRefusalSaysNothingWasSentAndWhatToDoNext() {
    let refused = ActionReport(result(["code": .string("window_target_not_found"), "effect": .string("refused"), "hint": .string("No window matches that target now."),
                                       "next_call": .object(["tool": .string("list_windows")])], error: true, text: "No eligible top-level windows"))
    #expect(refused.outcome == .refused)
    #expect(refused.line("click") == "NOT performed: No window matches that target now. effect=refused. Next: call windows.")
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
    #expect(DriverReplies.refusalCode(result(["refusal": .object(["code": .string("x")])])) == "x")
}

@Test @MainActor func theDriverIsHeldToItsRealContract() throws {
    #expect(throws: SoftFailure.self) { try DriverReplies.requireSuccess(result(["refusal": .object(["code": .string("stale_element_token")])])) }
    try DriverReplies.requireSuccess(result(["effect": .string("unverifiable"), "delivery": .object(["mode": .string("background")])]))
}

// MARK: Consent

@MainActor private final class ConsentLog {
    var action: [String] = []
    var sensitive: [String] = []
    var real: [String] = []
    var controlOn = true
    var extraSensitive: [String] = []
    var answer = true
    var allowReal = true
}

@MainActor private func consent(_ prompts: ConsentLog) -> AppConsent {
    AppConsent(approveAction: { message in prompts.action.append(message); return prompts.answer },
               approveSensitive: { message in
                   guard message.contains("take over your mouse") else { prompts.sensitive.append(message); return prompts.answer }
                   prompts.real.append(message)
                   return prompts.allowReal
               },
               controlOn: { prompts.controlOn },
               sensitiveIDs: { prompts.extraSensitive })
}

@Test @MainActor func whileControlIsOffEveryAppActionIsRefusedWithoutACard() async throws {
    let prompts = ConsentLog()
    prompts.controlOn = false
    let consent = consent(prompts)
    for app in ["com.t.alpha", "com.t.beta"] {
        await #expect(throws: ChatError.self) { try await consent.authorizeApp(bundleID: app, appName: app, action: "click") }
        await #expect(throws: ChatError.self) { try await consent.authorize(bundleID: app, appName: app, action: "click Delete", destructiveTarget: "Delete") }
    }
    #expect(prompts.action.isEmpty && prompts.sensitive.isEmpty && !prompts.controlOn)
    prompts.controlOn = true
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
}

@Test @MainActor func destructiveActionsAlwaysAsk() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts)
    try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
    try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
    #expect(prompts.action.count == 2)
}

@Test @MainActor func aSensitiveAppAsksOnEveryCallAndNeverThroughTheRememberedAppOrActionPrompts() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts)
    for _ in 0..<2 { try await consent.authorizeApp(bundleID: "com.1password.1password", appName: "1Password", action: "click Copy") }
    try await consent.authorize(bundleID: "com.1password.1password", appName: "1Password", action: "click Delete", destructiveTarget: "Delete")
    #expect(prompts.sensitive.count == 3 && prompts.action.isEmpty)
    #expect(prompts.sensitive.allSatisfy { $0.hasPrefix("Password manager: 1Password\n") } && prompts.sensitive[2].contains("Target: Delete"))
    prompts.answer = false
    await #expect(throws: ChatError.self) { try await consent.authorizeApp(bundleID: "com.1password.1password", appName: "1Password", action: "click") }
}

@Test @MainActor func theSettingsListMakesAnyAppSensitiveAtOnce() async throws {
    let prompts = ConsentLog()
    let consent = consent(prompts)
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
    #expect(prompts.sensitive.isEmpty)
    prompts.extraSensitive = ["COM.T.ALPHA"]
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
    #expect(prompts.sensitive.count == 1)
}

@Test @MainActor func systemSettingsAsksOnlyWhileAPrivacyPaneIsShown() async throws {
    let settings = RunningApp(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 103)
    for (title, asks) in [("Privacy & Security", true), ("Accessibility", true), ("Wi-Fi", false), ("Doc", false)] {
        let world = World(saveButton)
        await world.setWindowTitle(title)
        let prompts = ConsentLog()
        let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [settings] }, probe: { _, _ in FieldFacts(textual: true) })
        _ = try await control.execute(ComputerAction(operation: .click, app: "com.apple.systempreferences", target: "Save"))
        #expect(prompts.sensitive.count == (asks ? 1 : 0), "\(title)")
        #expect(prompts.sensitive.first?.hasPrefix("Privacy & Security settings: System Settings, \(title)\n") ?? !asks, "\(title)")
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
        _ = try await control.execute(ComputerAction(operation: .click, app: "com.apple.systempreferences", target: "Save"))
        #expect(prompts.sensitive.count == (asks ? 1 : 0), "\(title) \(sidebar)")
    }
}

@Test @MainActor func aDeniedSensitiveActionSendsNothingToTheDriver() async throws {
    let password = RunningApp(name: "1Password", bundleID: "com.1password.1password", pid: 104)
    let world = World(saveButton)
    let prompts = ConsentLog()
    prompts.answer = false
    let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [password] }, probe: { _, _ in FieldFacts(textual: true) })
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.1password.1password", target: "Save"))
    #expect(prompts.sensitive.count == 1)
    #expect(await !world.tools.contains("click"), "\(reply)")
}

@Test @MainActor func aDenialOnlyDeniesThatRequest() async throws {
    let prompts = ConsentLog()
    prompts.answer = false
    let consent = consent(prompts)
    try await consent.authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
    do { try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete"); Issue.record("A denial must throw") } catch { #expect(error is ChatError) }
    prompts.answer = true
    try await consent.authorizeApp(bundleID: "com.t.beta", appName: "Beta", action: "click")
    try await consent.authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
    #expect(prompts.action.count == 2)
}

// MARK: One driver, several apps

private actor World: DesktopDriverCalling {
    struct Node { let role: String; let label: String; var parent: Int? = nil; var format = "" }
    var nodes: [Node]
    var log: [(tool: String, args: [String: JSONValue])] = []
    var peak = 0
    var peakPerPid = 0
    var override: (@Sendable (String, [String: JSONValue]) -> JSONValue?)?
    private var snapshot = 0
    private var active: [Int: Int] = [:]
    private var views: [Int: String] = [:]
    private var extraWindow = false
    private var panel = false
    private var opensWindow = false
    private var lastID: [Int: String] = [:]
    var diffText: String?
    var windowTitle = "Doc"
    private var truncated = false
    private var withImage = false
    private var tookFocus = false
    private var shade = 0
    private var shadesOnAct = false
    private var hidden = false
    private var narrow = false
    private var mainID = 11

    init(_ nodes: [Node]) { self.nodes = nodes }
    func shadesOnAction() { shadesOnAct = true }
    func hideWindow() { hidden = true }
    func showsFloatingPanel() { panel = true }
    func resizeScreenshots() { narrow = true }
    func showWindow() { hidden = false }
    func setNodes(_ value: [Node]) { nodes = value }
    func truncate() { truncated = true }
    func capturesScreenshots() { withImage = true }
    func resizeWindow(to width: Int) { windowWidth = width }
    func launchTakesFocus() { tookFocus = true }
    func close() async {}
    func setOverride(_ value: @escaping @Sendable (String, [String: JSONValue]) -> JSONValue?) { override = value }
    func resetPeaks() { peak = 0; peakPerPid = 0 }
    func opensSecondWindowOnAction() { opensWindow = true }
    func setDiff(_ text: String) { diffText = text }
    func setWindowTitle(_ title: String) { windowTitle = title }
    func renumberMainWindow(to id: Int) { mainID = id }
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
    static func screenshot(shade: Int, width: Int = 400) -> String {
        let context = CGContext(data: nil, width: width, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(gray: CGFloat(shade) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 300))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return (data as Data).base64EncodedString()
    }

    private var windowWidth = 800

    func call(_ name: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        log.append((name, args))
        let pid = Self.pid(args)
        func number(_ value: Int) -> JSONValue { .number(Double(value)) }
        func window(_ id: Int, _ title: String, layer: Int = 0) -> JSONValue {
            .object(["window_id": number(id), "pid": number(pid), "title": .string(title), "layer": number(layer), "is_on_screen": .bool(!hidden), "z_index": number(id == 12 ? 5 : 1),
                     "bounds": .object(["x": number(0), "y": number(0), "width": number(windowWidth), "height": number(600)])])
        }
        switch name {
        case "list_windows":
            return ok(["windows": .array([window(mainID, windowTitle)] + (extraWindow ? [window(12, "Save")] : []) + (panel ? [window(13, "Fonts", layer: 3), window(14, "Tip", layer: 25)] : []))])
        case "get_window_state":
            // A screenshot-only read keeps the window's current snapshot and its tokens, as the driver does.
            if args["include_accessibility_tree"] == .bool(false) {
                let data: [String: JSONValue] = ["snapshot_id": .string(String(format: "s%08x", snapshot)), "pid": number(pid), "window_id": number(mainID)]
                guard withImage else { return ok(data) }
                var withCapture = data
                withCapture["capture_id"] = .string("cap1")
                return .object(["structuredContent": .object(withCapture), "content": .array([.object(["type": .string("image"), "data": .string(World.screenshot(shade: shade, width: narrow ? 300 : 400))])])])
            }
            snapshot += 1
            let id = String(format: "s%08x", snapshot)
            let query = args["query"]?.string?.lowercased() ?? ""
            let view = "\(query)|\(args["max_elements"]?.integer ?? 0)"
            let since = args["since"] == .string("latest")
            // Driver 0.38.0 cannot return a diff in elements form.
            if since, args["tree_format"] == .string("elements") { return .object(["isError": .bool(true), "structuredContent": .object(["code": .string("typed_output_mismatch")])]) }
            var data: [String: JSONValue] = ["snapshot_id": .string(id), "pid": number(pid), "window_id": number(mainID), "truncated": .bool(truncated)]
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
                        if !nodes[index].format.isEmpty { element["format"] = .string(nodes[index].format) }
                        return .object(element)
                    })
                }
            }
            views[pid] = view; lastID[pid] = id
            if withImage, args["include_screenshot"] == .bool(true) {
                data["capture_id"] = .string("cap1")
                return .object(["structuredContent": .object(data), "content": .array([.object(["type": .string("image"), "data": .string(World.screenshot(shade: shade, width: narrow ? 300 : 400))])])])
            }
            return ok(data)
        case "launch_app":
            var launched: [String: JSONValue] = ["pid": number(301), "name": .string("Gamma"), "bundle_id": args["bundle_id"] ?? .string("com.t.gamma"), "windows": .array([])]
            if tookFocus { launched["self_activation_suppressed"] = .bool(false) }
            return ok(launched)
        case "click", "type_text", "set_value", "press_key", "hotkey", "scroll", "drag", "invoke_menu", "verify_state":
            active[pid, default: 0] += 1
            peak = max(peak, active.values.reduce(0, +)); peakPerPid = max(peakPerPid, active[pid] ?? 0)
            try? await Task.sleep(for: .milliseconds(60))
            active[pid, default: 1] -= 1
            if opensWindow { extraWindow = true }
            if shadesOnAct { shade = 200 }
            if let override, let custom = override(name, args) { return custom }
            return ok(["effect": .string("confirmed"), "route": .string("accessibility"), "delivery": .object(["mode": .string("background")]), "status": .string("satisfied")])
        default: return .object(["isError": .bool(true)])
        }
    }
}

private let alpha = RunningApp(name: "Alpha", bundleID: "com.t.alpha", pid: 101)
private let beta = RunningApp(name: "Beta", bundleID: "com.t.beta", pid: 102)

/// The first Vision request in a process loads its models for many seconds, longer than a timeboxed look waits, so a look that reads the screen would time out behind it under parallel tests.
private let visionModels: Void = DesktopOCR.loadModels()

@MainActor private func rig(_ world: World, prompts: ConsentLog = ConsentLog(), facts: FieldFacts = FieldFacts(textual: true), probe: AppControl.Probe? = nil,
                            realPointer: Bool = true, sensitive: Bool = false, idle: TimeInterval = 100, seesImages: Bool = false, chromium: @escaping @Sendable (pid_t) -> Bool = { _ in false },
                            wake: @escaping AppControl.Wake = { _ in true }, comeForward: @escaping @MainActor @Sendable (pid_t, Int) async -> Bool = { _, _ in true },
                            budget: ComputerBudget = ComputerBudget(), extra: [RunningApp] = [], pulse: @escaping AppControl.Pulse = { _ in nil }) -> AppControl {
    _ = visionModels
    if sensitive { prompts.extraSensitive = ["com.t.alpha"] }
    return AppControl(client: world, consent: consent(prompts), budget: budget, trace: ToolTrace(), locks: AppLocks(),
               running: { [alpha, beta] + extra }, probe: probe ?? { _, _ in facts }, realPointer: { realPointer }, userIdle: { idle }, seesImages: { seesImages }, chromium: chromium, wake: wake, comeForward: comeForward, pulse: pulse)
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
    for operation in [ComputerOperation.click, .type, .set, .key, .menu, .scroll, .drag, .launch] {
        let output = try await read.call(arguments: ComputerAction(operation: operation, app: "com.t.alpha", target: "Save", text: "wrong"))
        #expect(output.text.contains("read_only_boundary"))
    }
    let meter = WorkerToolBudget(limit: 12)
    meter.readOnly = true
    let worker = WorkerTool(base: ComputerTool(control: control), budget: meter)
    #expect(try await worker.call(arguments: ComputerAction(operation: .click, app: "com.t.alpha", target: "Save")).text.contains("read_only_boundary"))
    let sent = await world.tools
    #expect(sent.isEmpty && prompts.action.isEmpty)
    #expect(try await read.call(arguments: ComputerAction(operation: .look, app: "com.t.alpha", target: "Save")).text.contains("Save"))
}

@Test @MainActor func twoAppsRunTogetherWhileOneAppIsServedInTurn() async throws {
    let world = World(saveButton)
    let control = rig(world)
    for app in ["com.t.alpha", "com.t.beta"] { _ = try await control.execute(ComputerAction(operation: .look, app: app, target: "Save")) }
    async let a = control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    async let b = control.execute(ComputerAction(operation: .click, app: "com.t.beta", target: "Save"))
    let (first, second) = try await (a, b)
    #expect(first.hasPrefix("Done: click") && second.hasPrefix("Done: click"))
    #expect(await world.peak == 2, "different apps overlap")
    await world.resetPeaks()
    async let c = control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    async let d = control.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "Body", text: "hi"))
    _ = try await (c, d)
    let peaks = (await world.peak, await world.peakPerPid)
    #expect(peaks == (1, 1), "one app is served one call at a time")
}

@Test @MainActor func everyAppKeepsOneSessionAndNoTwoShareOne() async throws {
    let world = World(saveButton)
    let control = rig(world)
    for app in ["com.t.alpha", "com.t.beta", "com.t.alpha"] {
        _ = try await control.execute(ComputerAction(operation: .look, app: app))
        _ = try await control.execute(ComputerAction(operation: .click, app: app, target: "Save"))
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

@Test @MainActor func everyActStartsInTheBackgroundChromiumIncluded() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let plain = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(plain.hasPrefix("Done: click") && plain.contains("route=background via=accessibility"), "\(plain)")
    let sent = await world.log.compactMap { $0.args["delivery_mode"]?.string }
    #expect(!sent.isEmpty && sent.allSatisfy { $0 == "background" })

    let chrome = rig(world, prompts: prompts, chromium: { $0 == 101 })
    _ = try await chrome.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let page = try await chrome.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    let click = try #require(await world.calls("click").last)
    #expect(page.hasPrefix("Done: click") && page.contains("route=background via="), "a Chromium app starts in the background like any other: \(page)")
    #expect(click["delivery_mode"] == .string("background") && prompts.real.isEmpty)

    let off = rig(world, realPointer: false, chromium: { _ in true })
    _ = try await off.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let before = await world.calls("click").count
    _ = try await off.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await world.calls("click").dropFirst(before).allSatisfy { $0["delivery_mode"] == .string("background") }, "with the setting off nothing goes real, even for Chromium")
}

@Test @MainActor func aPixelClickThatChangedNothingIsReportedAsNoEffectAndRetiresItsScreenshot() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    await world.setOverride { name, _ in
        name == "click" ? .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string("background")])]), "content": .array([])]) : nil
    }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(click.contains("effect=suspected_noop") && click.contains("verified=unknown") && click.contains("No visible change detected") && click.contains("route=real_fallback"), "\(click)")
    #expect(await world.calls("click").compactMap { $0["delivery_mode"]?.string } == ["background", "foreground"], "once in the background, once more with the real pointer, never a third")
    let shots = await world.calls("get_window_state").filter { $0["include_screenshot"] == .bool(true) }.count
    let again = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(again.hasPrefix("Done: click"), "a fresh screenshot is taken because the last act retired the old one: \(again)")
    #expect(await world.calls("get_window_state").filter { $0["include_screenshot"] == .bool(true) }.count > shots)

    await world.setDiff("~ [0] AXButton \"Saved\"")
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let changed = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(changed.contains("effect=verified") && !changed.contains("effect=suspected_noop"), "\(changed)")
}

@Test @MainActor func aPixelClickThatChangedNothingPointsToTheSettingWhenTheRealPointerIsOff() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    await world.setOverride { name, _ in
        name == "click" ? .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string("background")])]), "content": .array([])]) : nil
    }
    let control = rig(world, realPointer: false)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(click.contains("effect=suspected_noop") && click.contains(ComputerPointerSetting.label) && !click.contains("real_fallback"), "\(click)")
    #expect(await world.calls("click").count == 1, "with the setting off the act is not retried")
}

@Test @MainActor func aModelThatSeesImagesGetsTheLookAsASmallJPEGInTheClickSpace() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let text = try await rig(world).executeWithImage(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(text.image == nil)
    let blind = rig(world, seesImages: false)
    #expect(try await blind.executeWithImage(ComputerAction(operation: .look, app: "com.t.alpha")).image == nil)
    let result = try await rig(world, seesImages: true).executeWithImage(ComputerAction(operation: .look, app: "com.t.alpha"))
    let image = try #require(result.image)
    #expect(image.count <= ImageBudget.maxAttachedBytes && image.prefix(2) == Data([0xFF, 0xD8]))
    #expect(result.text.contains("Screenshot attached, 400x300 px"))
    #expect(await world.calls("get_window_state").last?["max_image_dimension"] == .number(0), "one native capture serves both the text read and the model's copy")
}

@Test @MainActor func aTreeWithNoTextRowsIsReadFromPixelsAndAModelWithoutImagesStillGetsAScreenshotForIt() async throws {
    let world = World([World.Node(role: "AXButton", label: "Reload"), World.Node(role: "AXTextField", label: "Address")])
    await world.capturesScreenshots()
    let text = try await rig(world, seesImages: false).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(text.contains("Reload") && text.contains("No screen text recognised."), "\(text)")
    #expect(await world.calls("get_window_state").last?["include_screenshot"] == .bool(true))

    let withText = World(saveButton)
    await withText.capturesScreenshots()
    let healthy = try await rig(withText, seesImages: false).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(!healthy.contains("screen text") && !healthy.contains("Screen text"), "\(healthy)")
    #expect(await withText.calls("get_window_state").allSatisfy { $0["include_screenshot"] == .bool(false) })
}

@Test func rowsMatchingAQueryComeFirstThenTheOnesAroundThemWithinTheLimit() {
    let lines = ["intro", "Résumé of Swift", "nav", "body one", "body two", "Swift is a high-level language", "footer", "legal"]
    let ranked = AppControl.ranked(lines, query: "swift", limit: 5) { $0 }
    #expect(ranked.matched == 2 && ranked.items == ["Résumé of Swift", "Swift is a high-level language", "intro", "nav", "body two"], "\(ranked)")
    #expect(AppControl.ranked(lines, query: "resume", limit: 8) { $0 }.items.first == "Résumé of Swift", "diacritics and case do not matter")
    #expect(AppControl.ranked(lines, query: "swift", limit: 1) { $0 }.items == ["Résumé of Swift"], "never more than the limit")
    let none = AppControl.ranked(lines, query: "zebra", limit: 3) { $0 }
    #expect(none.matched == 0 && none.items == ["intro", "Résumé of Swift", "nav"], "no match keeps the first rows")
    #expect(AppControl.ranked(lines, query: "", limit: 2) { $0 }.items == ["intro", "Résumé of Swift"])
}

@Test func textIsShrunkBelowLegibleOnlyWhenTheShownImageIsMuchNarrowerThanTheWindow() {
    func rows(height: CGFloat) -> [SnapshotRow] { [SnapshotRow(token: "s00000001:1", role: "AXStaticText", label: "body", frame: CGRect(x: 0, y: 0, width: 300, height: height)),
                                                    SnapshotRow(token: "s00000001:2", role: "AXButton", label: "Go", frame: CGRect(x: 0, y: 0, width: 50, height: 1))] }
    #expect(AppControl.shrinksTextBelowLegible(rows(height: 18), windowWidth: 2_560, shownWidth: 2_048) == false, "18 pt text at 0.8 is 14 px")
    #expect(AppControl.shrinksTextBelowLegible(rows(height: 18), windowWidth: 2_560, shownWidth: 1_000))
    #expect(AppControl.shrinksTextBelowLegible([SnapshotRow(token: "s00000001:1", role: "AXStaticText", label: "body")], windowWidth: 2_560, shownWidth: 100) == false, "no frames, no estimate")
    #expect(AppControl.shrinksTextBelowLegible([], windowWidth: 0, shownWidth: 100) == false)
}

@Test @MainActor func aLookReadsTheScreenWhenTheModelsCopyShrinksTextBelowLegibleButNotForAReadableWindow() async throws {
    let page = (0..<20).map { World.Node(role: "AXStaticText", label: "Paragraph \($0)") }
    let readable = World(page)
    await readable.capturesScreenshots()
    let small = try await rig(readable, seesImages: true).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(!small.contains("screen text"), "\(small)")

    let wide = World(page)
    await wide.capturesScreenshots()
    await wide.resizeWindow(to: 6_000)
    let big = try await rig(wide, seesImages: true).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(big.contains("No screen text recognised."), "OCR ran on the blank fixture screenshot: \(big)")

    let blind = World(page)
    await blind.capturesScreenshots()
    await blind.resizeWindow(to: 6_000)
    let noImage = try await rig(blind, seesImages: false).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(!noImage.contains("screen text"), "a model with no image has no shrunk copy to distrust")
}

@Test @MainActor func aQueryThatMatchesNoRowIsSaidSoAndReadFromTheScreenAndMatchingRowsLeadWithinTheAmount() async throws {
    let page = (0..<30).map { World.Node(role: "AXStaticText", label: $0 % 5 == 2 ? "Swift row \($0)" : "Row \($0)") }
    let world = World(page)
    await world.capturesScreenshots()
    let none = try await rig(world, seesImages: false).execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "zebra"))
    #expect(none.contains("No element row matches \"zebra\"") && none.contains("No screen text recognised."), "\(none)")
    #expect(await world.calls("get_window_state").contains { $0["include_screenshot"] == .bool(true) }, "a screenshot was taken to read it")

    let hits = try await rig(world, seesImages: false).execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "swift", amount: 5))
    let rowLines = hits.split(separator: "\n").filter { $0.hasPrefix("s0") && $0.contains("|") }
    #expect(rowLines.count == 5 && rowLines.allSatisfy { $0.contains("Swift row") } && hits.contains("matching \"swift\" first"), "\(hits)")
    #expect(!hits.contains("screen text"), "a matched query needs no OCR")
}

@Test @MainActor func launchUsesTheDriversLaunchAndItsOwnSession() async throws {
    let world = World(saveButton)
    let reply = try await rig(world).execute(ComputerAction(operation: .launch, app: "com.t.gamma"))
    let launches = await world.calls("launch_app")
    #expect(launches.count == 1 && launches[0]["bundle_id"] == .string("com.t.gamma") && launches[0]["session"]?.string?.hasPrefix("rick-gamma-") == true)
    #expect(reply.contains("launched Gamma (pid 301) in the background"))
    #expect(await !world.tools.contains("click"))
}

@Test @MainActor func aMenuTriesTheShortcutThenTheDriversMenuCallAndOnlyThenRealClicksInFront() async throws {
    let world = World([])
    let counter = Counter()
    await world.setOverride { tool, _ in
        tool == "hotkey" || (tool == "invoke_menu" && counter.next() <= 2) ? World.refusal("background_unavailable", hint: "menu item is disabled in the background") : nil
    }
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts, realPointer: false)
    let background = try await control.execute(ComputerAction(operation: .menu, app: "com.t.alpha", target: "cmd+s", text: "File > Save"))
    #expect(background.hasPrefix("NOT performed") && background.contains(ComputerPointerSetting.label) && background.contains("shortcut: ") && background.contains("menu: ") && !background.contains("foreground=true"))
    #expect(await world.tools.filter { ["click", "hotkey", "invoke_menu", "get_window_state"].contains($0) } == ["hotkey", "invoke_menu"], "no foreground call, and no window read to find a menu item")

    let live = rig(world, prompts: prompts)
    let forced = try await live.execute(ComputerAction(operation: .menu, app: "com.t.alpha", target: "cmd+s", text: "File > Save"))
    #expect(forced.hasPrefix("Done: menu File > Save.") && forced.contains("route=real_fallback"), "\(forced)")
    #expect(await world.tools.filter { ["hotkey", "invoke_menu"].contains($0) } == ["hotkey", "invoke_menu", "hotkey", "invoke_menu", "invoke_menu"])
    let menus = await world.calls("invoke_menu")
    #expect(menus[0]["path"] == .array([.string("File"), .string("Save")]) && menus[2]["delivery_mode"] == .string("foreground") && menus[1]["delivery_mode"] == nil)
}

@Test @MainActor func aMenuWithoutAShortcutIsChosenInTheBackgroundThroughTheDriver() async throws {
    let world = World([])
    let prompts = ConsentLog()
    let done = try await rig(world, prompts: prompts).execute(ComputerAction(operation: .menu, app: "com.t.alpha", text: "File > New"))
    #expect(done.hasPrefix("Done: menu File > New. ") && !done.contains("foreground"))
    let calls = await world.calls("invoke_menu")
    #expect(calls.count == 1 && calls[0]["path"] == .array([.string("File"), .string("New")]) && calls[0]["pid"] == .number(101) && calls[0]["window_id"] == .number(11))
    #expect(await !world.tools.contains("hotkey"))
}

@Test @MainActor func aMenuShortcutGoesOutAsAHotkeyWithNoElementTarget() async throws {
    let world = World([])
    let done = try await rig(world).execute(ComputerAction(operation: .menu, app: "com.t.alpha", target: "cmd+n", text: "File > New"))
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
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    let healed = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    let resent = await world.calls("click").count
    #expect(healed.hasPrefix("Done: click") && resent == 2, "one narrow look, one resend")

    let ambiguous = World([World.Node(role: "AXButton", label: "Save"), World.Node(role: "AXButton", label: "Save")])
    await ambiguous.setOverride { tool, _ in tool == "click" ? World.refusal("stale_element_token") : nil }
    let other = rig(ambiguous)
    _ = try await other.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    let reply = try await other.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "s00000001:0"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("matches 2 rows"))
    let sentClicks = await ambiguous.calls("click").count
    #expect(sentClicks == 1, "the refused click was the only one: an ambiguous match is never acted on")
}

private final class Counter: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)
    func next() -> Int { value.withLock { $0 += 1; return $0 } }
}

@Test @MainActor func aBatchStepWithAStaleTokenIsRetriedOnceWhenTheLookFindsExactlyOneMatch() async throws {
    let world = World([World.Node(role: "AXButton", label: "Save")])
    let counter = Counter()
    await world.setOverride { tool, _ in tool == "click" && counter.next() <= 2 ? World.refusal("stale_element_token") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: [ComputerStep(operation: .click, target: "s00000001:0")]))
    #expect(reply.contains("retried_stale: 1") && reply.contains("1. Done: click"), "\(reply)")
}

@Test @MainActor func aBatchStepWithAStaleTokenIsNotRetriedWhenTwoRowsMatch() async throws {
    let world = World([World.Node(role: "AXButton", label: "Save"), World.Node(role: "AXButton", label: "Save")])
    await world.setOverride { tool, _ in tool == "click" ? World.refusal("stale_element_token") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: [ComputerStep(operation: .click, target: "s00000001:0")]))
    let sent = await world.calls("click").count
    #expect(reply.hasPrefix("1. NOT performed") && !reply.contains("retried_stale") && sent == 1, "\(reply)")
}

@Test @MainActor func destructiveSecureAndDeniedActionsDoNotRun() async throws {
    let world = World([World.Node(role: "AXButton", label: "Delete Account"), World.Node(role: "AXTextField", label: "Name")])
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let done = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Delete Account"))
    #expect(done.hasPrefix("Done: click") && prompts.action.count == 1, "a destructive label asks every time")
    prompts.answer = false
    let denied = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Delete Account"))
    #expect(denied.hasPrefix("NOT performed"))
    let after = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "Name", text: "x"))
    #expect(!after.hasPrefix("NOT performed"), "a declined delete does not block the approved app")

    let secure = rig(world, facts: FieldFacts(secure: true, textual: true))
    _ = try await secure.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let typed = try await secure.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "Name", text: "hunter2"))
    #expect(typed.hasPrefix("NOT performed") && typed.contains("secure"))
    #expect(await world.calls("type_text").count == 1, "only the non-secure field was typed into")
}

@Test @MainActor func anActReportsWhatChangedAndAnyNewWindow() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    await world.opensSecondWindowOnAction()
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(reply.contains("\nChanged (rows matching \"Save\"): nothing changed in these rows; new window \"Save\" (id 12)."))
    let wide = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 11))
    #expect(wide.contains("s") && wide.contains("| button | Save"))
}

@Test @MainActor func requestsUseTheDriversRealArgumentNames() throws {
    func request(_ op: AppControl.Op, _ action: ComputerAction, token: String? = "s0000002a:14", capture: String? = "c1", foreground: Bool = false) throws -> AppControl.Call {
        try AppControl.request(op, action, token: token, pid: 5, window: 11, session: "rick-a-5", capture: capture, foreground: foreground)
    }
    #expect(try request(.click, ComputerAction(operation: .click)).args["element_token"] == .string("s0000002a:14"))
    let pixel = try request(.click, ComputerAction(operation: .click, x: 10, y: 20), token: nil)
    #expect(pixel.args["capture_id"] == .string("c1") && pixel.args["pid"] == .number(5) && pixel.args["window_id"] == .number(11))
    #expect(try request(.key, ComputerAction(operation: .key, text: "cmd+s"), token: nil).tool == "hotkey")
    #expect(try request(.key, ComputerAction(operation: .key, text: "cmd+s"), token: nil).args["keys"] == .array([.string("cmd"), .string("s")]))
    #expect(try request(.key, ComputerAction(operation: .key, text: "return"), token: nil).tool == "press_key")
    #expect(try request(.set, ComputerAction(operation: .set, text: "v")).tool == "set_value")
    #expect(try request(.type, ComputerAction(operation: .type, text: "hi")).args["delivery_mode"] == .string("background"))
    #expect(try request(.type, ComputerAction(operation: .type, text: "hi"), foreground: true).args["delivery_mode"] == .string("foreground"))
    #expect(throws: NotPerformed.self) { try request(.click, ComputerAction(operation: .click, x: 1, y: 1), token: nil, capture: nil) }
    #expect(throws: NotPerformed.self) { try request(.type, ComputerAction(operation: .type, text: "a\nb")) }
    #expect(throws: NotPerformed.self) { try request(.scroll, ComputerAction(operation: .scroll, text: "sideways")) }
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
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let first = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "s00000001:0"))
    let second = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "s00000001:1", text: "hi"))
    #expect(first.hasPrefix("Done: click") && second.hasPrefix("Done: type"))
    let clicked = await world.calls("click"), typed = await world.calls("type_text")
    #expect(clicked[0]["element_token"] == .string("s00000001:0"))
    #expect(typed[0]["element_token"] == .string("s00000002:1"), "the old token was carried to the snapshot the diff read made")
    #expect(await world.calls("get_window_state").filter { $0["query"] != nil }.isEmpty, "no narrow look was needed")
}

@Test @MainActor func theDiffReadIsNeverAskedForInElementsForm() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(reply.contains("Changed: nothing changed in these rows"))
    let diffs = await world.calls("get_window_state").filter { $0["since"] != nil }
    #expect(!diffs.isEmpty && diffs.allSatisfy { $0["tree_format"] == nil })
    await world.setDiff("since s00000002: 0 added, 1 changed, 0 removed.\n~ [1] AXTextArea = \"hello\"")
    let typed = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "Body", text: "hello"))
    #expect(typed.contains("1 rows differ") && typed.contains("~ [1] AXTextArea"))
}

// MARK: Input checks

private let menuNodes = [World.Node(role: "AXMenuBarItem", label: "File"), World.Node(role: "AXMenuItem", label: "Save", parent: 0)]

@Test @MainActor func aMenuShortcutFallbackGetsTheChecksOfAKeyPress() async throws {
    let world = World(menuNodes)
    await world.setOverride { tool, _ in tool == "invoke_menu" ? World.refusal("background_unavailable") : nil }
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    let sent = try await control.execute(ComputerAction(operation: .menu, app: "com.t.alpha", target: "cmd+delete", text: "File > Save"))
    #expect(sent.hasPrefix("Done: menu File > Save by shortcut") && prompts.action.count == 1 && prompts.action[0].contains("shortcut CMD+DELETE"))
    prompts.answer = false
    let refused = try await control.execute(ComputerAction(operation: .menu, app: "com.t.alpha", target: "cmd+delete", text: "File > Save"))
    #expect(refused.hasPrefix("NOT performed") && prompts.action.count == 2)
    #expect(await world.calls("hotkey").count == 1, "the declined shortcut was not sent")

    let secure = rig(world, probe: { _, _ in FieldFacts(secure: true) })
    let blocked = try await secure.execute(ComputerAction(operation: .menu, app: "com.t.alpha", target: "cmd+s", text: "File > Save"))
    #expect(blocked.hasPrefix("NOT performed") && blocked.contains("shortcut: Keyboard input refused"))
    #expect(await world.calls("hotkey").count == 1)
}

@Test @MainActor func returnAsksWhereItWouldSendOrSubmit() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let sent = try await rig(world, prompts: prompts).execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "return"))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("shortcut RETURN") && sent.hasPrefix("Done: press"))
    let quiet = ConsentLog()
    _ = try await rig(world, prompts: quiet, facts: FieldFacts()).execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "return"))
    #expect(quiet.action.isEmpty, "Return outside a text field and a destructive default button needs no prompt")
    #expect(await world.calls("press_key").count == 2)
}

@Test @MainActor func aKeyWithATokenChecksTheElementTheDriverFocusesFirst() async throws {
    let world = World([World.Node(role: "AXTextField", label: "Code")])
    let probed = Probed()
    let control = rig(world, probe: probed.probe { $0 == nil ? FieldFacts(textual: true) : FieldFacts(secure: true, textual: true) })
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", target: "s00000001:0", text: "a"))
    #expect(reply.hasPrefix("NOT performed") && probed.points == [CGPoint(x: 60, y: 25)])
    #expect(await world.calls("press_key").isEmpty)
}

@Test @MainActor func aPixelTypeIsCheckedAtTheClickedPoint() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let probed = Probed()
    let control = rig(world, probe: probed.probe { _ in FieldFacts(secure: true, textual: true) })
    let early = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi", x: 100, y: 50))
    #expect(early.hasPrefix("NOT performed") && early.contains("screenshot") && probed.points.isEmpty)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let reply = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi", x: 100, y: 50))
    #expect(reply.hasPrefix("NOT performed") && probed.points == [CGPoint(x: 200, y: 100)])
    #expect(await world.calls("type_text").isEmpty)
}

@Test @MainActor func typingWithoutATargetNeedsATextFieldInFocus() async throws {
    let world = World(saveButton)
    let reply = try await rig(world, facts: FieldFacts(), realPointer: false).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("not a text field") && reply.contains("press keys with key"), "\(reply)")
    let typed = try await rig(world).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi"))
    #expect(typed.hasPrefix("Done: type"))
    #expect(await world.calls("type_text").count == 1)
}

@Test @MainActor func aSecureRowIsRefusedWhateverTheProbeSays() async throws {
    let world = World([World.Node(role: "AXSecureTextField", label: "Code")])
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    for (op, text) in [(ComputerOperation.set, "1234"), (.type, "1234"), (.key, "a")] {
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
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "Body", text: "ls -la"))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("Exact text:\nls -la"))
    #expect(ComputerSafety.isShellInput(bundleID: "com.t.editor", node: UINode(role: "AXTextArea", title: "Terminal")))
}

// MARK: Rematching

@Test @MainActor func aLookAlikeAtTheSameIndexIsNeverClicked() async throws {
    let world = World([World.Node(role: "AXButton", label: "Reply"), World.Node(role: "AXButton", label: "Other")])
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    await world.setDiff("since s00000001: 0 added, 1 changed, 0 removed.\n~ [0] AXButton \"Reply All\"")
    _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Other"))
    await world.setNodes([World.Node(role: "AXButton", label: "Reply All"), World.Node(role: "AXButton", label: "Other")])
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "s00000001:0"))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("no longer in the window"))
    #expect(await world.calls("click").count == 1, "only the click on Other was sent")
}

@Test @MainActor func aNarrowReadWalksEnoughNodesAndACutShortReadIsNeverUnique() async throws {
    let world = World([World.Node(role: "AXButton", label: "Save")])
    let counter = Counter()
    await world.setOverride { tool, _ in tool == "click" && counter.next() == 1 ? World.refusal("stale_element_token") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save", amount: 5))
    #expect(await world.calls("get_window_state").allSatisfy { ($0["max_elements"]?.integer ?? 0) >= 250 }, "the driver counts nodes before it filters by query")
    await world.truncate()
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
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
    #expect(AppControl.render(ended) == "NOT performed: Background computer session ended. Start a new turn. effect=refused. Next: tell the user computer control ended.")
    #expect(AppControl.render(SoftFailure("The computer driver exited. No action was retried.")).hasSuffix("Next: tell the user computer control ended."))
    #expect(AppControl.render(SoftFailure("connection closed. It may have partially completed; look before repeating.")).hasSuffix("Next: look again, or ask the user."))

    let dying = Dying(base: World(saveButton))
    let control = AppControl(client: dying, consent: consent(ConsentLog()), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) })
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(reply.hasPrefix("NOT performed") && reply.hasSuffix("Next: tell the user computer control ended."))
}

private struct Dying: DesktopDriverCalling {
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
    let reply = try await rig(world).execute(ComputerAction(operation: .launch, app: "com.t.gamma"))
    #expect(reply.contains("launched Gamma (pid 301) but it took focus") && !reply.contains("in the background"))
}

// MARK: Web pages, other Spaces and the argument grammar

private let cgeventReply: @Sendable (String, [String: JSONValue]) -> JSONValue? = { name, _ in
    ["click", "scroll", "type_text", "press_key"].contains(name)
        ? .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string("foreground")])]), "content": .array([])]) : nil
}

private final class Tally: Sendable {
    private let seen = OSAllocatedUnfairLock(initialState: [Int]())
    func add(_ value: Int = 0) { seen.withLock { $0.append(value) } }
    var values: [Int] { seen.withLock { $0 } }
}

@Test func aWindowSignatureNoticesAChangedCellAndIgnoresACaretSizedOne() {
    let blank = PixelSignature(cells: [UInt8](repeating: 100, count: 1024))
    var caret = [UInt8](repeating: 100, count: 1024); caret[10] = 104
    var digit = [UInt8](repeating: 100, count: 1024); digit[10] = 120
    #expect(!blank.differs(from: PixelSignature(cells: caret)) && blank.differs(from: PixelSignature(cells: digit)) && !blank.differs(from: blank))
    let image = CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    image.setFillColor(gray: 0.2, alpha: 1); image.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
    let dark = PixelSignature(image.makeImage()!)
    image.setFillColor(gray: 0.8, alpha: 1); image.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
    #expect(dark != nil && dark?.differs(from: PixelSignature(image.makeImage()!)!) == true)
}

@Test @MainActor func aChangeOnlyThePixelsShowIsReportedAsChanged() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots(); await world.setOverride(cgeventReply); await world.shadesOnAction()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(click.contains("effect=verified") && click.contains("the window's pixels changed") && !click.contains("No visible change"), "\(click)")
    #expect(await world.calls("get_window_state").last?["include_screenshot"] == .bool(true))
    let again = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    let sentClicks = await world.calls("click").count
    #expect(again.hasPrefix("Done: click") && sentClicks == 3, "the screenshot taken to compare is not kept for aiming, so a fresh one is taken; the window no longer changes, so the click is sent once more with the real pointer: \(again)")
}

@Test @MainActor func aScrollThatNamesNothingGoesToTheWindowMiddleAndIsJudgedByPixelsToo() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots(); await world.setOverride(cgeventReply); await world.shadesOnAction()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let first = try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", text: "down"))
    #expect(first.contains("effect=verified") && first.contains("pixels changed"), "\(first)")
    var sent = await world.calls("scroll")
    #expect(sent[0]["x"] == .number(200) && sent[0]["y"] == .number(150) && sent[0]["capture_id"] == .string("cap1") && sent[0]["element_token"] == nil)
    let shots = await world.calls("get_window_state").filter { $0["include_screenshot"] == .bool(true) }.count
    let junk = try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", target: "page", text: "down"))
    sent = await world.calls("scroll")
    #expect(junk.hasPrefix("Done: scroll") && sent[1]["x"] == .number(200) && sent[1]["capture_id"] == .string("cap1"), "\(junk)")
    #expect(await world.calls("get_window_state").filter { $0["include_screenshot"] == .bool(true) }.count > shots, "a screenshot was taken because the last act retired the old one")
    let stale = try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", target: "s0000ffff:1", text: "down"))
    #expect(stale.hasPrefix("Done: scroll"), "\(stale)")
}

@Test func aCoordinatePairInTheTargetIsAPixelForClickTypeAndScrollOnly() {
    func target(_ op: AppControl.Op, _ text: String, x: Int = 0, y: Int = 0) -> (String, Int, Int) {
        let a = AppControl.pixelTarget(op, ComputerAction(operation: op, target: text, x: x, y: y))
        return (a.target, a.x ?? 0, a.y ?? 0)
    }
    #expect(target(.click, "107,543") == ("", 107, 543) && target(.click, "107 543") == ("", 107, 543) && target(.type, "(12, 7)") == ("", 12, 7) && target(.scroll, "5,6") == ("", 5, 6))
    #expect(target(.look, "12 30") == ("12 30", 0, 0), "a look target is a query")
    #expect(target(.click, "Save") == ("Save", 0, 0) && target(.click, "1,2,3") == ("1,2,3", 0, 0) && target(.click, "0,0") == ("0,0", 0, 0) && target(.click, "-4,9") == ("-4,9", 0, 0))
    #expect(target(.click, "9,9", x: 1, y: 2) == ("", 1, 2), "explicit x and y win, and the pair is never looked up as a label")
    #expect(target(.click, "x=60 y=480") == ("", 60, 480) && target(.click, "60x480") == ("", 60, 480) && target(.click, "60;480") == ("", 60, 480) && target(.click, "Item 60,480") == ("Item 60,480", 0, 0))
}

@Test @MainActor func aClickOnACoordinatePairLandsOnThatPixel() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let reply = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "107,143"))
    let sent = await world.calls("click")
    #expect(reply.hasPrefix("Done: click") && sent.count == 1 && sent[0]["x"] == .number(107) && sent[0]["y"] == .number(143) && sent[0]["capture_id"] == .string("cap1"), "\(reply)")
}

@Test @MainActor func pixelTypeScrollAndDragCarryTheScreenshotTheyAimedFrom() throws {
    func request(_ op: AppControl.Op, _ action: ComputerAction, capture: String? = "c1") throws -> AppControl.Call {
        try AppControl.request(op, action, token: nil, pid: 5, window: 11, session: "rick-a-5", capture: capture, foreground: true)
    }
    let type = try request(.type, ComputerAction(operation: .type, text: "hi", x: 3, y: 4))
    #expect(type.args["capture_id"] == .string("c1") && type.args["x"] == .number(3))
    #expect(try request(.scroll, ComputerAction(operation: .scroll, text: "down", x: 3, y: 4)).args["capture_id"] == .string("c1"))
    #expect(try request(.drag, ComputerAction(operation: .drag, x: 1, y: 2, endX: 3, endY: 4)).args["capture_id"] == .string("c1"))
    for (op, action) in [(AppControl.Op.type, ComputerAction(operation: .type, text: "hi", x: 3, y: 4)), (.scroll, ComputerAction(operation: .scroll, text: "down", x: 3, y: 4)), (.drag, ComputerAction(operation: .drag, x: 1, y: 2, endX: 3, endY: 4))] {
        #expect(throws: NotPerformed.self) { try request(op, action, capture: nil) }
    }
}

@Test @MainActor func keysFollowARealClickIntoAPageAccessibilityCannotSee() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots(); await world.setOverride(cgeventReply)
    let blind: AppControl.Probe = { _, _ in nil }
    let control = rig(world, probe: blind, chromium: { $0 == 101 })

    let early = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "end"))
    #expect(early.hasPrefix("NOT performed") && early.contains("could not check the field") && early.contains("click the field with x and y"), "\(early)")
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 110, y: 100))
    #expect(click.hasPrefix("Done: click"))
    let typed = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hello rick"))
    let key = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "end"))
    #expect(typed.hasPrefix("Done: type") && key.hasPrefix("Done: press"), "\(typed) \(key)")
    let sent = await world.calls("type_text") + world.calls("press_key")
    #expect(sent.count == 2 && sent.allSatisfy { $0["delivery_mode"] == .string("background") && $0["element_token"] == nil })

    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let aimed = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi", x: 110, y: 100))
    #expect(aimed.hasPrefix("Done: type"), "\(aimed)")
    #expect(await world.calls("type_text").last?["capture_id"] == .string("cap1"))
}

@Test @MainActor func keysAfterARealClickStillRefuseWhatAccessibilityShowsOrTheTitleGivesAway() async throws {
    let cases: [(String, AppControl.Probe, Bool)] = [("Doc", { _, _ in FieldFacts(secure: true, textual: true) }, false),
                                                     ("Sign in: enter your password", { _, _ in nil }, false)]
    for (title, probe, _) in cases {
        let world = World(saveButton)
        await world.capturesScreenshots(); await world.setOverride(cgeventReply); await world.setWindowTitle(title)
        let control = rig(world, probe: probe, chromium: { $0 == 101 })
        _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
        _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 110, y: 100))
        let typed = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "secret"))
        #expect(typed.hasPrefix("NOT performed") && typed.contains("Keyboard input refused"), "\(title) \(typed)")
        #expect(await world.calls("type_text").isEmpty)
    }
    let other = World(saveButton)
    let reply = try await rig(other, probe: { _, _ in nil }, chromium: { _ in false }).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi"))
    #expect(reply.contains("could not check the field") && reply.contains("ask the user to type it themselves"), "\(reply)")
    let secure = try await rig(other, facts: FieldFacts(secure: true)).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hi"))
    #expect(secure.contains("the field is secure"), "\(secure)")
}

@Test @MainActor func aChromiumAppIsAskedForItsPageTreeOnEveryLookAndOthersAreNot() async throws {
    let asked = Tally()
    let control = rig(World(saveButton), chromium: { $0 == 101 }, wake: { pid in asked.add(Int(pid)); return true })
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.beta"))
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(asked.values == [101, 101])
}

@Test @MainActor func aWindowOnAnotherSpaceIsBroughtHereByAnActOnceWhenTheRealPointerIsOn() async throws {
    let world = World(saveButton)
    await world.hideWindow()
    let forwarded = Tally()
    let control = rig(world, comeForward: { pid, window in forwarded.add(Int(pid) * 1000 + window); await world.showWindow(); return true })
    let key = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "a"))
    #expect(key.hasPrefix("Done: press") && forwarded.values == [101_011], "an act brings its window: \(key)")
    let look = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(look.contains("snapshot") && forwarded.values == [101_011], "a window already here is not brought again")
    await world.hideWindow()
    let again = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "a"))
    #expect(again.hasPrefix("Done: press") && forwarded.values.count == 2, "an act brings its window too: \(again)")
}

@Test @MainActor func aWindowThatCannotComeToThisSpaceSendsNothingAndNamesAppsOpen() async throws {
    for (pointer, forward) in [(false, true), (true, false)] {
        let world = World(saveButton)
        await world.hideWindow()
        let forwarded = Tally()
        let control = rig(world, realPointer: pointer, comeForward: { _, _ in forwarded.add(); return forward })
        for operation in [ComputerOperation.look, .key] {
            let reply = try await control.execute(ComputerAction(operation: operation, app: "com.t.alpha", text: "a"))
            #expect(reply.hasPrefix("NOT performed") && reply.contains("another Space") && reply.contains("computer launch Alpha") && reply.contains("never acts on a different app"), "\(reply)")
        }
        let reads = await world.calls("get_window_state"), keys = await world.calls("press_key")
        #expect(reads.isEmpty && keys.isEmpty && forwarded.values.count == (pointer ? 1 : 0))
    }
    let world = World(saveButton)
    await world.hideWindow()
    let stuck = try await rig(world, comeForward: { _, _ in true }).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(stuck.hasPrefix("NOT performed") && stuck.contains("computer launch Alpha"), "a window that stays away after coming forward is refused, not read")
}

@Test func aDriverRefusalSpeaksInTheComputerToolsWordsNotTheDrivers() {
    let hint = "Call list_windows for a current window_id, then get_window_state; use the capture_id of that screenshot and an element_token, with max_elements raised."
    let report = ActionReport(result(["code": .string("px_capture_unavailable"), "effect": .string("refused"), "hint": .string(hint), "next_call": .object(["tool": .string("bring_forward")])], error: true))
    for name in ["list_windows", "window_id", "get_window_state", "capture_id", "element_token", "max_elements"] { #expect(!report.message.contains(name), "\(name)") }
    #expect(report.line("click").contains("Call windows for a current window, then look;") && report.line("click").hasSuffix("Next: run computer launch with the app's name, then look again."))
    #expect(ActionReport(result([:], error: true, text: "get_window_state failed")).message == "look failed")
}

// MARK: Foreground fallback, aiming, batches and refusals

private func unverifiable(delivering mode: String) -> JSONValue {
    .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string(mode)])]), "content": .array([])])
}

private func menuFailure(_ text: String) -> JSONValue {
    .object(["isError": .bool(true), "structuredContent": .object([:]), "content": .array([.object(["type": .string("text"), "text": .string(text)])])])
}

@Test @MainActor func aChordTheBackgroundRefusedIsSentWithTheRealKeyboardButOneItDidNotShowIsNeverRepeated() async throws {
    let world = World(saveButton)
    await world.setOverride { name, args in
        name == "hotkey" ? (args["delivery_mode"]?.string == "foreground" ? unverifiable(delivering: "foreground") : World.refusal("background_unavailable", hint: "the window is covered")) : nil
    }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "cmd+b"))
    #expect(await modes(world, "hotkey") == ["background", "foreground"] && reply.contains("route=real_fallback") && reply.contains("could not take it"), "\(reply)")

    let silent = World(saveButton)
    await silent.setOverride { name, _ in name == "hotkey" ? unverifiable(delivering: "background") : nil }
    let quiet = rig(silent)
    _ = try await quiet.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let shown = try await quiet.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "cmd+b"))
    #expect(await silent.calls("hotkey").count == 1 && shown.contains("effect=suspected_noop") && !shown.contains("real_fallback"), "\(shown)")
}

@Test @MainActor func aChordThatWorksOutOfSightOrWithTheSettingOffIsNotRetried() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "hotkey" ? unverifiable(delivering: "background") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let save = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "Command+S"))
    #expect(await world.calls("hotkey").count == 1)
    #expect(save.contains("effect=suspected_noop") && save.contains("route=background") && !save.contains("real_fallback"), "\(save)")

    let off = rig(world, realPointer: false)
    _ = try await off.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let all = try await off.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "cmd+a"))
    #expect(await world.calls("hotkey").count == 2 && all.contains("turn on \"\(ComputerPointerSetting.label)\""), "\(all)")
}

@Test @MainActor func aGreyedOutMenuItemIsChosenOnceWithTheAppInFrontAndNeverLooped() async throws {
    let world = World([])
    let disabled = menuFailure("invoke_menu Edit > Select All: \"Select All\" is disabled. The menus it opened were closed. It may have partly run.")
    await world.setOverride { name, _ in name == "invoke_menu" ? disabled : nil }
    let forwarded = Tally()
    let control = rig(world, comeForward: { pid, window in forwarded.add(Int(pid) * 1000 + window); return true })
    let still = try await control.execute(ComputerAction(operation: .menu, app: "com.t.alpha", text: "Edit > Select All"))
    #expect(await world.calls("invoke_menu").count == 2 && forwarded.values == [101_011], "\(still)")
    #expect(still.hasPrefix("NOT performed") && still.contains("disabled even with Alpha in front") && still.contains("Next: look at the window"), "\(still)")

    let counter = Counter()
    await world.setOverride { name, _ in name == "invoke_menu" && counter.next() == 1 ? disabled : nil }
    let live = try await control.execute(ComputerAction(operation: .menu, app: "com.t.alpha", text: "Format > Font > Bold"))
    #expect(live.hasPrefix("Done: menu Format > Font > Bold.") && live.contains("route=real_fallback") && forwarded.values.count == 2, "\(live)")

    await world.setOverride { name, _ in name == "invoke_menu" ? disabled : nil }
    let before = await world.calls("invoke_menu").count
    let off = try await rig(world, realPointer: false).execute(ComputerAction(operation: .menu, app: "com.t.alpha", text: "Edit > Select All"))
    let afterOff = await world.calls("invoke_menu").count
    #expect(off.hasPrefix("NOT performed") && off.contains(ComputerPointerSetting.label) && afterOff == before + 1, "\(off)")
}

@Test @MainActor func aMenuItemThatDoesNotExistIsNotRetriedInFront() async throws {
    let world = World([])
    await world.setOverride { name, _ in name == "invoke_menu" ? World.refusal("menu_path_unavailable", hint: "no menu item \"Select Line...\" under Edit") : nil }
    let forwarded = Tally()
    let reply = try await rig(world, comeForward: { _, _ in forwarded.add(); return true }).execute(ComputerAction(operation: .menu, app: "com.t.alpha", text: "Edit > Select Line..."))
    #expect(reply.hasPrefix("NOT performed") && reply.contains("no menu item") && reply.contains("Next: look with the menu's name as target") && forwarded.values.isEmpty, "\(reply)")
    #expect(await world.calls("invoke_menu").count == 1)
}

@Test @MainActor func aPixelActWithoutALastScreenshotReturnsOneToAimFromInsteadOfClickingBlind() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    let first = try await control.executeWithImage(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(first.text.hasPrefix("NOT performed") && first.text.contains("no screenshot of this window had been shown") && first.text.contains("Next: aim again") && first.text.contains("Screenshot attached, 400x300"), "\(first.text)")
    let blindClicks = await world.calls("click")
    #expect(first.image != nil && blindClicks.isEmpty)
    let second = try await control.executeWithImage(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(second.text.hasPrefix("Done: click") && second.image == nil)
    let aimed = await world.calls("click")
    #expect(aimed.count == 1 && aimed[0]["capture_id"] == .string("cap1"), "the one it showed is the one it aimed on")

    let textOnly = World(saveButton)
    await textOnly.capturesScreenshots()
    let blind = try await rig(textOnly, seesImages: false).execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 1, y: 1))
    #expect(blind.hasPrefix("NOT performed") && blind.contains("Next: aim again"), "a text-only model gets no image, so no image is claimed: \(blind)")
}

@Test @MainActor func aPixelActAfterTheWindowChangedSizeReturnsTheNewScreenshotAndSendsNothing() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "tab"))
    await world.resizeScreenshots()
    let moved = try await control.executeWithImage(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    let movedClicks = await world.calls("click")
    #expect(moved.text.contains("now 300x300 px, not the 400x300 px you aimed from") && moved.image != nil && movedClicks.isEmpty, "\(moved.text)")
    let again = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(again.hasPrefix("Done: click"), "\(again)")
}

@Test @MainActor func aCoordinatePairInTheTargetAlongsideXAndYIsStillAPixelClick() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    for action in [ComputerAction(operation: .click, app: "com.t.alpha", target: "60,480", x: 60, y: 480), ComputerAction(operation: .click, app: "com.t.alpha", target: "x=60 y=480")] {
        let reply = try await control.execute(action)
        #expect(reply.hasPrefix("Done: click") && !reply.contains("No row labelled"), "\(reply)")
    }
    let sent = await world.calls("click")
    #expect(sent.count == 2 && sent.allSatisfy { $0["x"] == .number(60) && $0["y"] == .number(480) })
}

@Test @MainActor func aChangeAfterAClickOnTextOrAGroupIsOnlyWeakEvidence() async throws {
    let world = World([World.Node(role: "AXStaticText", label: "Colored square"), World.Node(role: "AXButton", label: "Save")])
    await world.setOverride { name, _ in name == "click" ? unverifiable(delivering: "background") : nil }
    await world.setDiff("~ [1] AXButton \"Save\" = \"1\"")
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let text = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Colored square"))
    #expect(text.contains("effect=unverified") && text.contains("verified=unknown") && text.contains("Weak evidence") && text.contains("parent row"), "\(text)")
    let button = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(button.contains("effect=verified") && !button.contains("Weak evidence"), "\(button)")
}

@Test func aWeakRoleIsDoubtedOnlyWhenTheDriverDidNotConfirm() {
    func report(_ effect: String) -> ActionReport { ActionReport(result(["effect": .string(effect), "route": .string("cgevent")])) }
    var changed = report("changed")
    #expect(changed.doubt(role: "AXStaticText") != nil && changed.effect == "unconfirmed" && changed.verified == "unknown")
    var confirmed = report("confirmed")
    #expect(confirmed.doubt(role: "AXGroup") == nil && confirmed.effect == "confirmed")
    var button = report("changed")
    #expect(button.doubt(role: "AXButton") == nil && button.effect == "changed")
}

@Test @MainActor func severalWindowsDefaultToTheFrontmostAndTheOthersAreListed() async throws {
    let world = World(saveButton)
    await world.opensSecondWindowOnAction()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    let look = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(!look.hasPrefix("NOT performed") && look.contains("Used the frontmost of 2 windows, 12 \"Save\". Others: 11 \"Doc\" on screen. Pass window to use another."), "\(look)")
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(12))
    let pinned = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 11))
    #expect(!pinned.contains("Used the frontmost"))
}

@Test @MainActor func aFloatingPanelIsListedMarkedAndCanBeLookedAtButIsNeverTheDefaultWindow() async throws {
    let world = World(saveButton)
    await world.showsFloatingPanel()
    let control = rig(world)
    let list = try await control.execute(ComputerAction(operation: .windows, app: "com.t.alpha"))
    #expect(list.contains("13 | Fonts | 800x600 | floating panel") && list.contains("11 | Doc") && !list.contains("Tip"), "\(list)")
    let look = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(11))
    #expect(look.contains("Open floating panels: 13 \"Fonts\"") && !look.contains("Tip"), "\(look)")
    let inside = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 13))
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(13) && !inside.contains("not open any more"), "\(inside)")
}

@Test @MainActor func aPanelIsNotedBesideAnyOtherWindowsAndNeedsToBeOnScreenAndBigEnough() {
    func info(_ id: Int, layer: Int, onScreen: Bool = true, size: CGFloat = 300) -> AppControl.WindowInfo {
        AppControl.WindowInfo(id: id, title: "w\(id)", layer: layer, onScreen: onScreen, bounds: CGRect(x: 0, y: 0, width: size, height: size))
    }
    let all = [info(1, layer: 0), info(2, layer: 0), info(3, layer: 3), info(4, layer: 8, onScreen: false), info(5, layer: 3, size: 30), info(6, layer: 101)]
    #expect(all.filter(\.isPanel).map(\.id) == [3])
    let note = AppControl.windowNote(requested: 0, chosen: all[0], among: all)
    #expect(note?.contains("Others: 2 \"w2\" on screen.") == true && note?.contains("Open floating panels: 3 \"w3\"") == true, "\(note ?? "")")
    #expect(AppControl.windowNote(requested: 0, chosen: all[0], among: [all[0], all[2]])?.hasPrefix("Open floating panels: 3") == true)
}

@Test @MainActor func theFrontmostWindowIsNotedOnlyWhenNoneWasNamedAndOthersExist() {
    func window(_ id: Int, onScreen: Bool = true) -> AppControl.WindowInfo { AppControl.WindowInfo(id: id, title: "w\(id)", layer: 0, onScreen: onScreen, bounds: CGRect(x: 0, y: 0, width: 800, height: 600)) }
    let both = [window(1), window(2, onScreen: false)]
    #expect(AppControl.windowNote(requested: 0, chosen: both[0], among: both)?.contains("Others: 2 \"w2\" hidden") == true)
    #expect(AppControl.windowNote(requested: 2, chosen: both[1], among: both) == nil && AppControl.windowNote(requested: 0, chosen: both[0], among: [both[0]]) == nil)
}

@Test @MainActor func typingShortTextAtAButtonGridGoesOutAsKeyPressesThroughTheRealKeyboard() async throws {
    let world = World(saveButton)
    let control = rig(world, facts: FieldFacts())
    let typed = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "12+30"))
    let sent = await world.calls("type_text")
    #expect(typed.hasPrefix("Done: type") && sent.count == 1 && sent[0]["delivery_mode"] == .string("foreground") && sent[0]["element_token"] == nil, "\(typed)")

    let long = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: String(repeating: "1", count: 40)))
    #expect(long.hasPrefix("NOT performed") && long.contains("for a button grid, click its buttons by token or press keys with key") && sent.count == 1, "\(long)")
    let secure = try await rig(world, facts: FieldFacts(secure: true)).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "12"))
    #expect(secure.contains("the field is secure"))
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let button = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", target: "Save", text: "12"))
    #expect(button.hasPrefix("NOT performed") && button.contains("not a text field"), "a typed target that is a button stays refused")
    #expect(await world.calls("type_text").count == 1)
}

@Test @MainActor func aBatchRunsInOrderReportsOnlyTheLastDiffInFullAndAttachesOneScreenshot() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    let steps = [ComputerStep(operation: .click, target: "Save"), ComputerStep(operation: .key, text: "tab"), ComputerStep(operation: .scroll, text: "down", x: 10, y: 10)]
    let result = try await control.executeWithImage(ComputerAction(app: "com.t.alpha", steps: steps))
    let acts = await world.tools.filter { ["click", "press_key", "scroll"].contains($0) }
    #expect(acts == ["click", "press_key", "scroll"], "\(result.text)")
    #expect(result.text.components(separatedBy: "\nChanged").count - 1 == 1 && result.text.contains("1. Done: click") && result.text.contains("3. Done: scroll"), "\(result.text)")
    #expect(result.image != nil && result.text.contains("Screenshot attached") && result.text.contains("the window after the last step"))
}

@Test @MainActor func aBatchStepCarriesItsScrollAmount() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", target: "Save"))
    _ = try await control.execute(ComputerAction(app: "com.t.alpha", steps: [ComputerStep(operation: .scroll, text: "down", amount: 7)]))
    #expect(await world.calls("scroll").last?["amount"] == .number(7))
}

@Test @MainActor func aPixelActIsRefusedWhenTheWindowChangedSizeSinceTheLookItAimedFrom() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    await world.resizeWindow(to: 900)
    let refused = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(refused.hasPrefix("NOT performed") && refused.contains("moved or was resized") && refused.contains("look with pixels=true"), "\(refused)")
    #expect(await world.calls("click").isEmpty)
}

@Test @MainActor func aBatchStopsAtTheFirstFailureAndSaysWhatWasNotSent() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "press_key" ? World.refusal("background_unavailable", hint: "refused by the fixture") : nil }
    let control = rig(world)
    let steps = [ComputerStep(operation: .click, target: "Save"), ComputerStep(operation: .key, text: "tab"),
                 ComputerStep(operation: .click, target: "Save"), ComputerStep(operation: .key, text: "a")]
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: steps))
    let clicks = await world.calls("click").count, presses = await world.calls("press_key").count
    #expect(clicks == 1 && presses == 2, "the refused key is tried once more with the real keyboard, and the fixture refuses that too")
    #expect(reply.contains("2. NOT performed") && reply.contains("Stopped at step 2 of 4; 2 later steps were not sent."), "\(reply)")
}

@Test @MainActor func aPixelStepAfterAStepThatChangedTheWindowStopsTheBatchButATokenStepDoesNot() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "click" ? unverifiable(delivering: "background") : nil }
    await world.setDiff("~ [1] AXTextArea \"Body\" = \"1\"")
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let pixel = [ComputerStep(operation: .click, target: "Save"), ComputerStep(operation: .scroll, text: "down", x: 10, y: 10), ComputerStep(operation: .key, text: "tab")]
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: pixel))
    #expect(reply.contains("1. Done: click") && reply.contains("effect=verified") && reply.contains("Stopped at step 1 of 3; 2 later steps were not sent."), "\(reply)")
    let sentAfterStop = (await world.calls("scroll").count, await world.calls("press_key").count)
    #expect(reply.contains("Step 2 aims at pixels") && reply.contains("Next: look, then continue.") && sentAfterStop == (0, 0))
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let tokens = [ComputerStep(operation: .click, target: "Save"), ComputerStep(operation: .scroll, target: "Body", text: "down"), ComputerStep(operation: .key, text: "tab")]
    let all = try await control.execute(ComputerAction(app: "com.t.alpha", steps: tokens))
    let sent = (await world.calls("scroll").count, await world.calls("press_key").count)
    #expect(!all.contains("Stopped at step") && sent == (1, 1), "\(all)")
}

@Test @MainActor func aWarningOrWeakEvidenceFromAnEarlierStepSurvivesTheBatchTrim() async throws {
    let world = World([World.Node(role: "AXStaticText", label: "Colored square"), World.Node(role: "AXButton", label: "Save")])
    await world.setOverride { name, _ in name == "click" ? unverifiable(delivering: "foreground") : nil }
    await world.setDiff("~ [1] AXButton \"Save\" = \"1\"")
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let steps = [ComputerStep(operation: .click, target: "Colored square"), ComputerStep(operation: .key, text: "tab")]
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: steps))
    let first = reply.components(separatedBy: "\n2. ")[0]
    #expect(first.contains("WARNING: the driver brought the app to the front") && first.contains("Weak evidence"), "\(reply)")
    #expect(!first.contains("Changed") && !first.contains("No visible change"), "the ordinary chatter of a step that is not the last is still trimmed")
}

@Test @MainActor func aDragIsRefusedUpFrontInABatchAndNothingIsSent() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: [ComputerStep(operation: .click, target: "Save"), ComputerStep(operation: .drag, x: 5, y: 5)]))
    #expect(reply.hasPrefix("NOT performed: drag is not batchable; send it as a single action") && reply.contains("Next: send the drag alone"), "\(reply)")
    let sent = (await world.calls("click").count, await world.calls("drag").count)
    #expect(sent == (0, 0))
}

@Test @MainActor func aBatchRunsInTheOuterAppAndIsCapped() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(app: "com.t.alpha", steps: [ComputerStep(operation: .key, text: "tab")]))
    #expect(reply.hasPrefix("1. Done: press") && reply.contains("in com.t.alpha"), "\(reply)")
    let many = Array(repeating: ComputerStep(operation: .key, text: "tab"), count: ComputerStep.limit + 1)
    let before = await world.calls("press_key").count
    let capped = try await control.execute(ComputerAction(app: "com.t.alpha", steps: many))
    let after = await world.calls("press_key").count
    #expect(capped.hasPrefix("NOT performed") && capped.contains("at most 8 steps") && capped.contains("Next: send the first 8") && after == before)
}

@Test @MainActor func aBatchIsReadOnlyOnlyWhenEveryStepIs() async throws {
    #expect(ComputerAction(steps: [ComputerStep(operation: .look), ComputerStep(operation: .verify)]).isObservation)
    #expect(!ComputerAction(operation: .look, steps: [ComputerStep(operation: .look), ComputerStep(operation: .click)]).isObservation)
    #expect(ComputerAction(operation: .look).isObservation && !ComputerAction(operation: .click).isObservation)
    let world = World(saveButton)
    let tool = ReadOnlyComputerTool(control: { rig(world) })
    let refused = try await tool.call(arguments: ComputerAction(operation: .look, app: "com.t.alpha", steps: [ComputerStep(operation: .click, target: "Save")]))
    let sentTools = await world.tools
    #expect(refused.text.hasPrefix("read_only_boundary") && sentTools.isEmpty)
}

@Test @MainActor func aBatchIsSuggestedAfterTwoSingleActsWithoutALook() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    var replies: [String] = []
    for _ in 0..<4 { replies.append(try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "tab"))) }
    #expect(replies.map { $0.contains("Hint: when the next moves are clear, send them together as steps") } == [false, true, false, true], "\(replies)")
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let again = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "tab"))
    #expect(!again.contains("Hint:"), "a look starts the count again")
}

@Test @MainActor func aThirdScrollInARowSuggestsLookingForTheNamedItem() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    var replies: [String] = []
    for _ in 0..<4 { replies.append(try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", target: "Save", text: "down"))) }
    #expect(replies.map { $0.contains("look with its name as target") } == [false, false, true, false], "\(replies)")
}

private let longList = (0..<30).map { World.Node(role: "AXStaticText", label: "Row \($0)") }

@Test @MainActor func aScrollAtAnElementOutsideTheWindowAsksTheDriverToRevealIt() async throws {
    let world = World(longList)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", target: "Row 25", text: "down"))
    _ = try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", target: "Row 2", text: "down"))
    let calls = await world.calls("scroll")
    #expect(calls.count == 2 && calls[0]["reveal"] == .bool(true) && calls[1]["reveal"] == nil, "\(calls)")
}

@Test @MainActor func aStaleWindowIdFallsToTheSameAppsFrontWindowOnceAndSaysSo() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let first = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 99))
    #expect(first.hasPrefix("Alpha window 11,") && first.contains("Window 99 is not open any more, so window 11 \"Doc\" of this app was used. Pass window 11 from now on."), "\(first)")
    let acted = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", window: 99, text: "tab"))
    #expect(acted.hasPrefix("Done") && acted.contains("Window 99 is not open any more"), "\(acted)")
    #expect(await world.calls("press_key").first?["window_id"] == .number(11))
}

@Test @MainActor func aWindowThatCameBackUnderANewIdIsFoundByItsTitleNotJustByTheFront() async throws {
    let world = World(saveButton)
    await world.opensSecondWindowOnAction()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 11))
    _ = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", window: 11, text: "tab"))
    await world.renumberMainWindow(to: 21)
    let again = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 11))
    #expect(again.hasPrefix("Alpha window 21,") && again.contains("Window 11 is not open any more, so window 21 \"Doc\""), "the front is the Save sheet, 12: \(again)")
}

@Test @MainActor func aWindowThatIsNeitherOpenNorReplaceableIsStillRefused() async throws {
    let world = World(saveButton)
    await world.hideWindow()
    let control = rig(world, realPointer: false)
    let hidden = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", window: 99))
    #expect(hidden.hasPrefix("NOT performed") && hidden.contains("minimized or on another Space"), "\(hidden)")
}

@Test @MainActor func aLoneMenuTitleReturnsItsItemsWithoutReadingTheWindowAgain() async throws {
    let world = World(menuNodes)
    await world.setOverride { tool, _ in
        tool == "invoke_menu" ? .object(["structuredContent": .object(["menu_items": .array([.string("Undo"), .string("Select All")]), "menu": .string("Edit")]), "content": .array([])]) : nil
    }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let listed = try await control.execute(ComputerAction(operation: .menu, app: "com.t.alpha", text: "Edit"))
    #expect(listed.hasPrefix("Menu Edit holds: Undo, Select All. Nothing was pressed") && listed.contains("menu with text \"Edit > <item>\""), "\(listed)")
    #expect(await world.tools == ["list_windows", "get_window_state", "get_window_state", "list_windows", "invoke_menu"], "a tree with no text rows is photographed once, and no window is read after the listing")
}

private let formatted = [World.Node(role: "AXTextArea", label: "Rick test line", format: "selection chars 0-14: regular, Helvetica 12pt")]

@Test @MainActor func aLookShowsTheFormatOfATextAreaAfterItsRow() async throws {
    let world = World(formatted)
    let look = try await rig(world).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(look.contains("| textarea | Rick test line |") && look.contains("| selection chars 0-14: regular, Helvetica 12pt"), "\(look)")
}

@Test func aFormatClaimIsABoldItalicOrRegularCheckAndNothingElse() {
    func claim(_ text: String) -> String {
        guard let found = AppControl.formatClaim(text) else { return "none" }
        return "\(found.bold.map(String.init) ?? "-")/\(found.italic.map(String.init) ?? "-")"
    }
    #expect(claim("bold") == "true/-" && claim("Bold italic") == "true/true" && claim("not bold") == "false/-" && claim("not italic") == "-/false")
    #expect(claim("regular") == "false/false" && claim("plain") == "false/false" && claim("not bold, italic") == "false/true")
    #expect(claim("") == "none" && claim("not") == "none" && claim("Rick test line") == "none" && claim("not regular") == "none" && claim("bold statement") == "none")
}

private func verifyOutcome(_ status: String) -> JSONValue {
    .object(["structuredContent": .object(["status": .string(status), "stable": .bool(status == "satisfied")]), "content": .array([])])
}

@Test @MainActor func aFormattingClaimIsCheckedAgainstTheTextAreasFontAndNeverFromTheLook() async throws {
    let world = World(formatted)
    let control = rig(world)
    await world.setOverride { tool, _ in tool == "verify_state" ? verifyOutcome("satisfied") : nil }
    let bold = try await control.execute(ComputerAction(operation: .verify, app: "com.t.alpha", text: "bold"))
    #expect(bold.contains("verified=true") && !bold.contains("unverified"), "\(bold)")
    let sent = try #require(await world.calls("verify_state").first)
    let element = try #require(sent["expect"]?.array?.first?["element"])
    #expect(element["selector"]?["role"] == .string("AXTextArea") && element["bold"] == .bool(true) && element["italic"] == nil && element["value_equals"] == nil)

    await world.setOverride { tool, _ in tool == "verify_state" ? verifyOutcome("unsatisfied") : nil }
    let wrong = try await control.execute(ComputerAction(operation: .verify, app: "com.t.alpha", target: "Rick test line", text: "bold"))
    #expect(wrong.contains("verified=false") && wrong.contains("does not have that format"), "\(wrong)")
    #expect(try #require(await world.calls("verify_state").last?["expect"]?.array?.first?["element"]?["selector"])["label_contains"] == .string("Rick test line"))

    await world.setOverride { tool, _ in tool == "verify_state" ? verifyOutcome("unknown") : nil }
    let unknown = try await control.execute(ComputerAction(operation: .verify, app: "com.t.alpha", text: "not italic"))
    #expect(unknown.contains("verified=unknown") && unknown.contains("the format is unverified") && unknown.contains("never claim it from how the text looks"), "\(unknown)")
}

@Test @MainActor func anOrdinaryVerifyTextIsStillAValueCheck() async throws {
    let world = World(formatted)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .verify, app: "com.t.alpha", target: "Name", text: "Rick"))
    let element = try #require(await world.calls("verify_state").first?["expect"]?.array?.first?["element"])
    #expect(element["value_equals"] == .string("Rick") && element["bold"] == nil)
}

@Test @MainActor func everyRefusalEndsWithAConcreteNext() async throws {
    let codes = ["element_disabled", "point_outside_window", "target_occluded", "window_minimized", "background_unavailable", "px_capture_unavailable", "px_frame_mismatch", "stale_element_token",
                 "element_not_visible", "menu_path_unavailable", "set_value_unavailable", "lane_busy", "permission_required", "invalid_argument", "window_target_not_found", "target_focus_unconfirmed"]
    for code in codes {
        let line = ActionReport(result(["code": .string(code), "effect": .string("refused"), "hint": .string("no")], error: true)).line("click")
        #expect(line.hasSuffix(".") && line.contains("Next: ") && !line.hasSuffix("Next: ask the user."), "\(code): \(line)")
    }

    let world = World(saveButton)
    let key = try await rig(world).execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "hyper+z"))
    #expect(key.hasPrefix("NOT performed") && key.contains("Next: use type for literal text, or a key or chord such as cmd+l"), "\(key)")
    let keysSent = await world.calls("press_key").count + world.calls("hotkey").count
    #expect(keysSent == 0)

    let spent = try await rig(world, budget: ComputerBudget(calls: 0)).execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(spent.hasPrefix("NOT performed") && spent.contains("Next: report progress to the user and stop"), "\(spent)")
}

@Test @MainActor func aLinkInMailIsNeverClickedAndTheModelIsToShowTheAddress() async throws {
    let mail = RunningApp(name: "Mail", bundleID: "com.apple.mail", pid: 103)
    let world = World([World.Node(role: "AXLink", label: "Reset your password"), World.Node(role: "AXButton", label: "Archive")])
    let control = rig(world, extra: [mail])
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.apple.mail"))
    let link = try await control.execute(ComputerAction(operation: .click, app: "com.apple.mail", target: "Reset your password"))
    #expect(link.hasPrefix("NOT performed") && link.contains("does not click links in Mail") && link.contains("Next: read the full URL") && link.contains("browse or apps open"), "\(link)")
    #expect(await world.calls("click").isEmpty)
    let button = try await control.execute(ComputerAction(operation: .click, app: "com.apple.mail", target: "Archive"))
    #expect(button.hasPrefix("Done: click"))
}

@Test @MainActor func withControlOnNoAppIsAskedAboutByNameOrBundleIDButASensitiveOneStillAsks() async throws {
    let prompts = ConsentLog()
    let appConsent = consent(prompts)
    try await appConsent.authorizeApp(bundleID: "Gamma", appName: "Gamma", action: "launch Gamma")
    try await appConsent.authorizeApp(bundleID: "com.t.gamma", appName: "Gamma", action: "click")
    #expect(prompts.sensitive.isEmpty)
    try await appConsent.authorizeApp(bundleID: "com.1password.1password", appName: "1Password", action: "click")
    #expect(prompts.sensitive.count == 1, "a sensitive app still asks every time")
}

// MARK: Route rule: background first, checked, then the real pointer once

private func accessibilityReply(_ effect: String = "unverifiable", delivery mode: String = "background") -> JSONValue {
    .object(["structuredContent": .object(["effect": .string(effect), "route": .string("accessibility"), "delivery": .object(["mode": .string(mode)])]), "content": .array([])])
}

/// What the driver says to a call: `background` when it was sent in the background, `foreground` when the real pointer carried it.
private func answering(background: JSONValue, foreground: JSONValue = accessibilityReply("confirmed", delivery: "foreground")) -> @Sendable (String, [String: JSONValue]) -> JSONValue? {
    { name, args in
        guard ["click", "type_text", "press_key", "hotkey", "scroll", "drag", "set_value"].contains(name) else { return nil }
        return args["delivery_mode"] == .string("foreground") ? foreground : background
    }
}

/// The user's idle seconds, a `step` quieter at each read.
private final class IdleClock: Sendable {
    private let step: Double
    private let state = OSAllocatedUnfairLock(initialState: (seconds: 0.0, reads: 0))
    init(step: Double) { self.step = step }
    var reads: Int { state.withLock { $0.reads } }
    func next() -> TimeInterval { state.withLock { $0.reads += 1; $0.seconds += step; return $0.seconds } }
}

private func modes(_ world: World, _ tool: String) async -> [String] { await world.calls(tool).compactMap { $0["delivery_mode"]?.string } }

@Test @MainActor func anAccessibilityPressThatReportedSuccessIsNeverSentAgainEvenWhenNothingShowed() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: accessibilityReply()))
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click") == ["background"] && click.contains("effect=suspected_noop") && !click.contains("real_fallback"), "\(click)")
}

@Test @MainActor func aClickSentAsEventsThatChangedNothingIsSentOnceMoreWithTheRealPointerAndSaysSo() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: unverifiable(delivering: "background"), foreground: accessibilityReply("confirmed", delivery: "foreground")))
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click") == ["background", "foreground"], "once in the background, once with the real pointer, never a third")
    #expect(click.hasPrefix("Done: click") && click.contains("route=real_fallback via=accessibility") && click.contains("effect=verified") && click.contains("sent once more with the real pointer"), "\(click)")
    let sent = try #require(await world.calls("click").last)
    #expect(sent["element_token"] != nil && sent["pid"] != nil, "the retry carries a token that is current, since the first check read the window again")
}

@Test @MainActor func theRealRetryOfAGuardedClickDoesNotAskTheApprovalAgain() async throws {
    let world = World([World.Node(role: "AXButton", label: "Delete")])
    await world.setOverride(answering(background: unverifiable(delivering: "background"), foreground: unverifiable(delivering: "foreground")))
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Delete"))
    #expect(await modes(world, "click") == ["background", "foreground"] && click.contains("route=real_fallback"), "\(click)")
    #expect(prompts.action.count == 1, "one act, one approval: \(prompts.action)")
}

@Test @MainActor func aSensitiveAppIsAskedBeforeTheRealRetryAndADeclineKeepsTheBackgroundResult() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: unverifiable(delivering: "background"), foreground: unverifiable(delivering: "foreground")))
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts, sensitive: true, idle: 0)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let allowed = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(prompts.real.count == 1 && prompts.real[0].contains("take over your mouse and keyboard to click"), "\(prompts.real)")
    #expect(await modes(world, "click") == ["background", "foreground"] && allowed.contains("route=real_fallback"), "\(allowed)")

    prompts.allowReal = false
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let declined = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click").dropFirst(2) == ["background"] && declined.hasPrefix("NOT performed"), "a declined takeover sends nothing real: \(declined)")
}

@Test @MainActor func anAppWithControlOnWaitsForTheUsersHandsToBeIdleBeforeTheRealRetry() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: unverifiable(delivering: "background"), foreground: unverifiable(delivering: "foreground")))
    let prompts = ConsentLog()
    let clock = IdleClock(step: 1.5)
    let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [alpha, beta] },
                             probe: { _, _ in FieldFacts(textual: true) }, realPointer: { true }, userIdle: { clock.next() })
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(clock.reads >= 2 && prompts.real.isEmpty && click.contains("route=real_fallback"), "\(clock.reads) \(click)")
}

@Test @MainActor func aWindowAwayFromThisSpaceIsOnlyBroughtForwardByAnActThatRoutePolicyAllows() async throws {
    let world = World(saveButton)
    await world.hideWindow()
    let forwarded = Tally()
    let prompts = ConsentLog()
    prompts.allowReal = false
    let control = rig(world, prompts: prompts, sensitive: true, comeForward: { pid, _ in forwarded.add(Int(pid)); await world.showWindow(); return true })
    let look = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(look.hasPrefix("NOT performed") && look.contains("another Space") && forwarded.values.isEmpty, "a look never moves a window: \(look)")
    let key = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "a"))
    #expect(key.hasPrefix("NOT performed") && forwarded.values.isEmpty && prompts.real.count == 1, "a declined takeover does not bring it: \(key)")
    prompts.allowReal = true
    let again = try await control.execute(ComputerAction(operation: .key, app: "com.t.alpha", text: "a"))
    #expect(again.hasPrefix("Done: press") && forwarded.values == [101], "\(again)")
}

@Test @MainActor func anAccessibilityPressTheWindowShowsIsNeverSentAgain() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: accessibilityReply()))
    await world.setDiff("~ [0] AXButton \"Saved\"")
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click") == ["background"] && click.contains("route=background via=accessibility") && click.contains("effect=verified"), "\(click)")
}

@Test @MainActor func aClickOnTextIsSilentWhenItWorkedSoNoChangeDoesNotSendItAgain() async throws {
    let world = World([World.Node(role: "AXStaticText", label: "Colored square"), World.Node(role: "AXButton", label: "Save")])
    await world.setOverride(answering(background: accessibilityReply()))
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let text = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Colored square"))
    #expect(await modes(world, "click") == ["background"] && text.contains("effect=suspected_noop") && !text.contains("real_fallback"), "\(text)")
}

@Test @MainActor func anActTheBackgroundRefusedIsSentWithTheRealPointerAtOnceAndWithTheSettingOffIsReportedInstead() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: World.refusal("background_unavailable", hint: "the window is covered")))
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click") == ["background", "foreground"] && click.hasPrefix("Done: click") && click.contains("route=real_fallback") && click.contains("could not take it"), "\(click)")

    let off = rig(world, realPointer: false)
    _ = try await off.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let before = await world.calls("click").count
    let refused = try await off.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    let after = await world.calls("click").count
    #expect(refused.hasPrefix("NOT performed") && refused.contains("allow the real mouse and keyboard in Settings") && after == before + 1, "\(refused)")
}

@Test @MainActor func anActThatFailedOrCouldNotBeReadBackIsNotSentAgain() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: menuFailure("Clicking \"Save\" failed with accessibility error -25204. It may have partly run.")))
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let failed = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    let clicks = await world.calls("click").count
    #expect(failed.hasPrefix("Failed: click") && clicks == 1, "\(failed)")

    let unread = World(saveButton)
    await unread.setOverride(answering(background: accessibilityReply()))
    await unread.setDiff("")
    let blind = rig(unread, realPointer: true)
    let noLook = try await blind.execute(ComputerAction(operation: .click, app: "com.t.alpha", x: 3, y: 4))
    let sent = await unread.calls("click")
    #expect(noLook.hasPrefix("NOT performed") && sent.isEmpty)
}

@Test @MainActor func aSetAndAScrollIntoViewHaveNoRealRouteAndAreNeverRetried() async throws {
    let rows = (0..<20).map { World.Node(role: $0 == 19 ? "AXButton" : "AXGroup", label: $0 == 19 ? "Far" : "Row \($0)") } + [World.Node(role: "AXSlider", label: "Volume")]
    let world = World(rows)
    await world.setOverride(answering(background: accessibilityReply()))
    let control = rig(world)
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", amount: 60))
    let set = try await control.execute(ComputerAction(operation: .set, app: "com.t.alpha", target: "Volume", text: "5"))
    #expect(await world.calls("set_value").count == 1 && set.contains("effect=suspected_noop") && !set.contains("real_fallback"), "\(set)")
    let scroll = try await control.execute(ComputerAction(operation: .scroll, app: "com.t.alpha", target: "Far", text: "down"))
    let scrolls = await world.calls("scroll")
    #expect(scrolls.count == 1 && scrolls[0]["reveal"] == .bool(true) && !scroll.contains("real_fallback"), "\(scroll)")
}

@Test @MainActor func typedTextIsSentOnceMoreOnlyWhenTheFieldReadsBackWithoutIt() async throws {
    func typed(field value: String?) async throws -> (reply: String, modes: [String]) {
        let world = World(saveButton)
        await world.setOverride(answering(background: unverifiable(delivering: "background"), foreground: unverifiable(delivering: "foreground")))
        let control = rig(world, probe: { _, _ in FieldFacts(textual: true, value: value) })
        _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
        let reply = try await control.execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hello"))
        return (reply, await modes(world, "type_text"))
    }
    let empty = try await typed(field: "")
    #expect(empty.modes == ["background", "foreground"] && empty.reply.contains("route=real_fallback") && empty.reply.contains("effect=suspected_noop") && empty.reply.contains("though it was sent with the real pointer"), "\(empty.reply)")
    let landed = try await typed(field: "say hello there")
    #expect(landed.modes == ["background"] && !landed.reply.contains("real_fallback"), "\(landed.reply)")
    let unreadable = try await typed(field: nil)
    #expect(unreadable.modes == ["background"] && unreadable.reply.contains("could not be checked") && !unreadable.reply.contains("real_fallback"), "\(unreadable.reply)")
}

@Test @MainActor func aDragTheBackgroundRefusedGetsOneRealRetry() async throws {
    let shot = World(saveButton)
    await shot.capturesScreenshots()
    await shot.setOverride(answering(background: World.refusal("background_unavailable", hint: "a drag-and-drop session started"), foreground: unverifiable(delivering: "foreground")))
    let dragging = rig(shot)
    _ = try await dragging.execute(ComputerAction(operation: .look, app: "com.t.alpha", pixels: true))
    let drag = try await dragging.execute(ComputerAction(operation: .drag, app: "com.t.alpha", x: 10, y: 10, endX: 90, endY: 90))
    #expect(await modes(shot, "drag") == ["background", "foreground"] && drag.contains("route=real_fallback"), "\(drag)")
}

@Test @MainActor func aChromiumActThatShowsNothingGetsTheSameOneRetryOnlyThroughRoutePolicy() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(background: unverifiable(delivering: "background"), foreground: unverifiable(delivering: "foreground")))
    let prompts = ConsentLog()
    prompts.allowReal = false
    let control = rig(world, prompts: prompts, sensitive: true, chromium: { $0 == 101 })
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let refused = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click") == ["background"] && prompts.real.count == 1 && !refused.contains("real_fallback"), "\(refused)")
    prompts.allowReal = true
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(await modes(world, "click") == ["background", "background", "foreground"])
}

@Test @MainActor func textForATerminalIsTypedByKeysAndAnythingElseMayBePasted() async throws {
    let terminal = World(saveButton)
    _ = try await rig(terminal, facts: FieldFacts(textual: true, terminal: true)).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "ls"))
    #expect(await terminal.calls("type_text").first?["keys_only"] == .bool(true))
    let plain = World(saveButton)
    _ = try await rig(plain).execute(ComputerAction(operation: .type, app: "com.t.alpha", text: "hello"))
    #expect(await plain.calls("type_text").first?["keys_only"] == nil)
}

@Test func theGuideNoLongerOffersTheModelAForegroundChoice() throws {
    #expect(!ComputerAction.generationSchema.debugDescription.contains("foreground") && !ComputerTool(control: { throw CancellationError() }).description.contains("foreground=true"))
}

@Test @MainActor func quotesInTypedTextAndTargetsNeverEndTheQuotedPartOfAnIntent() {
    let typed = AppControl.intent(.type, ComputerAction(operation: .type, app: "Notes", target: "Say \"in\"", text: "pay \"in\" cash"))
    #expect(typed.filter { $0 == "\"" }.count == 4, "\(typed)")
    #expect(typed == "type \"pay 'in' cash\" into \"Say 'in'\" in Notes")
    #expect(AppControl.intent(.set, ComputerAction(operation: .set, app: "Notes", target: "Volume", text: "a\" in \"b")) == "set \"Volume\" to \"a' in 'b\" in Notes")
}

@Test @MainActor func aTokenTargetIsNamedByItsRowInTheLatestSnapshotAndOtherwiseByTheToken() async throws {
    let click = ComputerAction(operation: .click, app: "Chrome", target: "s0000000f:19")
    #expect(AppControl.intent(.click, click, label: "Learn \"more\"") == "click \"Learn 'more'\" in Chrome")
    #expect(AppControl.intent(.click, click, label: "") == "click element s0000000f:19 in Chrome")
    #expect(AppControl.intent(.click, click) == "click element s0000000f:19 in Chrome")
    #expect(AppControl.intent(.click, ComputerAction(operation: .click, app: "Chrome", target: "Save"), label: "Other") == "click \"Save\" in Chrome")

    let steps = OSAllocatedUnfairLock(initialState: [String]())
    let trace = ToolTrace()
    _ = trace.subscribe { event in if case .started(_, "act", let argument) = event { steps.withLock { $0.append(argument) } } }
    let control = AppControl(client: World(saveButton), consent: consent(ConsentLog()), budget: ComputerBudget(), trace: trace, locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) })
    _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "s00000001:0"))
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "s00000001:0"))
    #expect(steps.withLock { $0 } == ["click element s00000001:0 in com.t.alpha", "click \"Save\" in com.t.alpha"])
}

@Test @MainActor func anActAfterTheTurnEndedDoesNotBringTheOverlayBack() async throws {
    let status = ComputerUseStatus()
    let overlay = DesktopOverlay(status: status)
    let box = ControlBox()
    let control = AppControl(client: World(saveButton), consent: consent(ConsentLog()), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) },
                             realPointer: { await box.control?.finish(); return false }, overlay: overlay)
    box.control = control
    _ = try? await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(status.app == nil)
}

@MainActor private final class ControlBox { var control: AppControl? }

@Test func theComputerSchemaTypesEveryRequiredFieldAsAScalarOrListTheTurnLoopCanFillWhenOmitted() throws {
    let schema = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ComputerTool(control: { throw CancellationError() }).parameters)) as? [String: Any])
    let fields = try #require(schema["properties"] as? [String: [String: Any]])
    let required = try #require(schema["required"] as? [String])
    #expect(required.contains("steps") && !required.contains("operation"))
    for name in required { #expect(["string", "integer", "number", "boolean", "array"].contains(fields[name]?["type"] as? String ?? ""), "\(name)") }
}

@Test func everyEffectReadsAsOneOfFourLabels() {
    func label(_ effect: String) -> String {
        ActionReport(.object(["structuredContent": .object(["effect": .string(effect)])])).label
    }
    #expect(label("confirmed") == "verified" && label("changed") == "verified")
    #expect(label("none") == "suspected_noop" && label(ActionReport.noVisibleChange) == "suspected_noop")
    #expect(label("unverifiable") == "unverified" && label("unconfirmed") == "unverified" && label("") == "unverified")
    #expect(label("refused") == "refused")
}

@Test @MainActor func theAppListNamesAMenuBarAppsKind() async throws {
    let bar = RunningApp(name: "Bar", bundleID: "com.t.bar", pid: 110, kind: "menubar")
    let list = try await rig(World(saveButton), extra: [bar]).execute(ComputerAction(operation: .apps))
    #expect(list.contains("Bar | com.t.bar | pid 110 | menubar") && !list.contains("Alpha | com.t.alpha | pid 101 |  "), "\(list)")
}

@Test @MainActor func anActWaitsOneSecondAndLongerWhileTheWindowShowsABusyIndicator() async throws {
    let world = World(saveButton)
    let polls = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(world, pulse: { _ in (busy: polls.withLock { $0 += 1; return $0 } < 15, hash: 1) })
    _ = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    let start = ContinuousClock.now
    _ = try await control.execute(ComputerAction(operation: .click, app: "com.t.alpha", target: "Save"))
    #expect(ContinuousClock.now - start >= .milliseconds(1400))
    #expect(ContinuousClock.now - start < .seconds(5.5))
}

@Test @MainActor func aLookThatFindsNoRowsSaysNothingWasReadAndAsksTheChromiumPageAgain() async throws {
    let world = World([])
    let woken = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(world, chromium: { _ in true }, wake: { _ in woken.withLock { $0 += 1 }; return false })
    let text = try await control.execute(ComputerAction(operation: .look, app: "com.t.alpha"))
    #expect(text.contains("No content was read") && text.contains("Do not describe"), "\(text)")
    #expect(woken.withLock { $0 } >= 2, "the empty read woke the page again")
    let screenshots = await world.calls("get_window_state").compactMap { $0["include_screenshot"] }
    #expect(screenshots.last == .bool(true))
}
