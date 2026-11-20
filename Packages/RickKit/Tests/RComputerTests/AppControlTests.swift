import ApplicationServices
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

private func verdict(_ report: ActionReport) -> JSONValue? {
    ActionVerdict.parse(report.verdict(#"click "Save" [s0000002a:14]"#, next: nil))
}

@Test func anActionReportMapsEffectToTheVerdict() {
    func verdict(_ effect: String) -> JSONValue? {
        let report = ActionReport(result(["effect": .string(effect), "route": .string("accessibility"), "delivery": .object(["mode": .string("pointer")])]))
        return ActionVerdict.parse(report.verdict(#"click "Save" [s0000002a:14]"#, next: nil))
    }
    #expect(verdict("confirmed")?["effect"] == .string("confirmed") && verdict("confirmed")?["verified"] == .bool(true) && verdict("confirmed")?["route"] == .string("ax"))
    #expect(verdict("unverifiable")?["effect"] == .string("unverifiable") && verdict("unverifiable")?["verified"] == .bool(false))
    #expect(verdict("suspected_noop")?["effect"] == .string("suspected_noop") && verdict("partial")?["effect"] == .string("partial"))
    #expect(verdict("confirmed")?["warning"] == nil && verdict("confirmed")?["delivery"] == nil, "the model is told nothing about a delivery mode")
}

@Test func aRefusalSaysNothingWasSentAndWhatToDoNext() {
    let refused = ActionReport(result(["code": .string("window_target_not_found"), "effect": .string("refused"), "hint": .string("No window matches that target now."),
                                       "next_call": .object(["tool": .string("list_windows")])], error: true, text: "No eligible top-level windows"))
    #expect(refused.outcome == .refused)
    let reply = verdict(refused)
    #expect(reply?["effect"] == .string("refused") && reply?["error_code"] == .string("window_target_not_found") && reply?["verified"] == .bool(false))
    #expect(reply?["hint"]?.string?.hasPrefix("Nothing was sent") == true)
    let bare = verdict(ActionReport(result(["effect": .string("refused")], error: true)))
    #expect(bare?["hint"]?.string?.hasSuffix("or a keyboard shortcut.") == true)
    let failed = ActionReport(result([:], error: true, text: "boom"))
    #expect(failed.outcome == .failed && verdict(failed)?["effect"] == .string("unverifiable"), "an error that may have run is never a refusal")
}

@Test func aRefusalCodeIsReadFromEveryPlaceTheDriverPutsIt() {
    let nested = ActionReport(result(["refusal": .object(["code": .string("stale_element"), "message": .string("snapshot superseded")])], error: true))
    #expect(nested.outcome == .refused && verdict(nested)?["summary"]?.string?.contains("snapshot superseded") == true && verdict(nested)?["error_code"] == .string("stale_element"))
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
        _ = try await control.execute(ComputerAction(action: .click, app: "com.apple.systempreferences", element_token: "Save"))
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
        _ = try await control.execute(ComputerAction(action: .click, app: "com.apple.systempreferences", element_token: "Save"))
        #expect(prompts.sensitive.count == (asks ? 1 : 0), "\(title) \(sidebar)")
    }
}

@Test @MainActor func aDeniedSensitiveActionSendsNothingToTheDriver() async throws {
    let password = RunningApp(name: "1Password", bundleID: "com.1password.1password", pid: 104)
    let world = World(saveButton)
    let prompts = ConsentLog()
    prompts.answer = false
    let control = AppControl(client: world, consent: consent(prompts), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [password] }, probe: { _, _ in FieldFacts(textual: true) })
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.1password.1password", element_token: "Save"))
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
    struct Node { let role: String; let label: String; var parent: Int? = nil; var format = ""; var inSheet = false; var framed = true }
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
    private var popupOnAct = false
    private var popupShown = false
    private var lastID: [Int: String] = [:]
    var diffText: String?
    private var diffSheet: [Int] = []
    var windowTitle = "Doc"
    private var truncated = false
    private var withImage = false
    private var shade = 0
    private var shadesOnAct = false
    private var retitleOnAct: String?
    private var hidden = false
    private var minimizedWindow = false
    private var windowless = false
    private var narrow = false
    private var mainID = 11
    private var listed: [JSONValue]?
    private var renumberOnAct: Int?
    private var breakListOnAct = false, listBreaks = false
    private var narrowOnAct = false
    private var preparation: JSONValue?
    private var listedOnAct: [JSONValue]?

    init(_ nodes: [Node]) { self.nodes = nodes }
    /// What `list_windows` answers, in place of the one window the fixture has.
    func lists(_ windows: [JSONValue]) { listed = windows }
    static func window(_ id: Int, _ title: String, pid: Int = 101, layer: Int = 0, onScreen: Bool? = true, minimized: Bool = false, subrole: String? = nil, main: Bool = false, focused: Bool = false,
                       width: Int = 800, height: Int = 600, z: Int = 1) -> JSONValue {
        var fields: [String: JSONValue] = ["window_id": .number(Double(id)), "pid": .number(Double(pid)), "title": .string(title), "layer": .number(Double(layer)), "minimized": .bool(minimized),
                                           "is_main": .bool(main), "is_focused": .bool(focused), "z_index": .number(Double(z)),
                                           "bounds": .object(["x": .number(0), "y": .number(0), "width": .number(Double(width)), "height": .number(Double(height))])]
        if let onScreen { fields["is_on_screen"] = .bool(onScreen) }
        if let subrole { fields["subrole"] = .string(subrole) }
        return .object(fields)
    }
    /// What `prepare_target` answers; without one the screen is clear.
    func prepares(_ preparation: TargetPreparation, text: String) { self.preparation = ComputerReply.success(text, preparation.json) }
    func answersPrepare(with reply: JSONValue) { preparation = reply }
    /// What `list_windows` answers once an act has run.
    func listsAfterAct(_ windows: [JSONValue]) { listedOnAct = windows }
    func renumbersMainWindowOnAction(to id: Int) { renumberOnAct = id }
    func breaksWindowListOnAction() { breakListOnAct = true }
    func shrinksScreenshotsOnAction() { narrowOnAct = true }
    func shadesOnAction() { shadesOnAct = true }
    func retitlesOnAction(_ title: String) { retitleOnAct = title }
    func hideWindow() { hidden = true }
    func minimizeWindow() { hidden = true; minimizedWindow = true }
    func closeEveryWindow() { windowless = true }
    func showsFloatingPanel() { panel = true }
    func resizeScreenshots() { narrow = true }
    func showWindow() { hidden = false }
    func setNodes(_ value: [Node]) { nodes = value }
    func truncate() { truncated = true }
    func capturesScreenshots() { withImage = true }
    func resizeWindow(to width: Int) { windowWidth = width }
    func close() async {}
    func setOverride(_ value: @escaping @Sendable (String, [String: JSONValue]) -> JSONValue?) { override = value }
    func resetPeaks() { peak = 0; peakPerPid = 0 }
    func opensSecondWindowOnAction() { opensWindow = true }
    func opensPopupOnAction() { popupOnAct = true }
    func setDiff(_ text: String, sheet: [Int] = []) { diffText = text; diffSheet = sheet }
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
            .object(["window_id": number(id), "pid": number(pid), "title": .string(title), "layer": number(layer), "is_on_screen": .bool(!hidden), "minimized": .bool(minimizedWindow), "on_current_space": hidden && !minimizedWindow ? .bool(false) : .null, "z_index": number(id == 12 ? 5 : 1),
                     "bounds": .object(["x": number(0), "y": number(0), "width": number(windowWidth), "height": number(600)])])
        }
        switch name {
        case "list_windows":
            if listBreaks { return .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string("the window list is unavailable")])])]) }
            if let listed { return ok(["windows": .array(listed)]) }
            return ok(["windows": .array((windowless ? [] : [window(mainID, windowTitle)]) + (extraWindow ? [window(12, "Save")] : []) + (popupShown ? [window(31, "", layer: 101)] : []) + (panel ? [window(13, "Fonts", layer: 3), window(14, "Tip", layer: 25)] : []))])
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
                if !diffSheet.isEmpty { data["sheet_rows"] = .array(diffSheet.map { number($0) }) }
            } else {
                if since { data["since_status"] = .string("view_changed") }
                var keep = Set<Int>()
                for (index, node) in nodes.enumerated() where query.isEmpty || node.label.lowercased().contains(query) {
                    var at: Int? = index
                    while let current = at, keep.insert(current).inserted { at = nodes[current].parent }
                }
                if !since {
                    data["elements"] = .array(keep.sorted().map { index in
                        var element: [String: JSONValue] = ["element_token": .string("\(id):\(index)"), "element_index": number(index), "role": .string(nodes[index].role), "label": .string(nodes[index].label)]
                        if nodes[index].framed { element["frame"] = .object(["x": number(10), "y": number(10 + 40 * index), "width": number(100), "height": number(30)]) }
                        if nodes[index].inSheet { element["in_sheet"] = .bool(true) }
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
        case "prepare_target": return preparation ?? ComputerReply.success("Window is ready.", TargetPreparation().json)
        case "launch_app":
            let launched: [String: JSONValue] = ["pid": number(301), "name": .string("Gamma"), "bundle_id": args["bundle_id"] ?? .string("com.t.gamma"), "windows": .array([])]
            return ok(launched)
        case "click", "type_text", "set_value", "press_key", "hotkey", "scroll", "drag", "move_cursor", "set_window", "invoke_menu", "verify_state":
            active[pid, default: 0] += 1
            peak = max(peak, active.values.reduce(0, +)); peakPerPid = max(peakPerPid, active[pid] ?? 0)
            try? await Task.sleep(for: .milliseconds(60))
            active[pid, default: 1] -= 1
            if opensWindow { extraWindow = true }
            if popupOnAct { popupShown = true }
            if shadesOnAct { shade = 200 }
            if let renumberOnAct { mainID = renumberOnAct }
            if let listedOnAct { listed = listedOnAct }
            if breakListOnAct { listBreaks = true }
            if narrowOnAct { narrow = true }
            if let retitleOnAct { windowTitle = retitleOnAct }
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

@MainActor private func rig(_ world: any DesktopDriverCalling, prompts: ConsentLog = ConsentLog(), facts: FieldFacts = FieldFacts(textual: true), probe: AppControl.Probe? = nil,
                            realPointer: Bool = true, sensitive: Bool = false, seesImages: Bool = false, chromium: @escaping @Sendable (pid_t) -> Bool = { _ in false },
                            wake: @escaping AppControl.Wake = { _ in true }, comeForward: @escaping @MainActor @Sendable (pid_t, Int) async -> Bool = { _, _ in true },
                            budget: ComputerBudget = ComputerBudget(), extra: [RunningApp] = [], frontmost: Bool = false, pulse: @escaping AppControl.Pulse = { _ in nil }, audit: AppControl.Audit? = nil,
                            displays: @escaping @MainActor @Sendable () -> [DisplayInfo] = { [screen] }, windowOwner: @escaping @Sendable (Int) -> pid_t? = { _ in nil },
                            landing: @escaping AppControl.Landing = { _ in AppControl.DropSpot(pid: 101, bundleID: "com.t.alpha", name: "Alpha") }) -> AppControl {
    _ = visionModels
    if sensitive { prompts.extraSensitive = ["com.t.alpha"] }
    return AppControl(client: world, consent: consent(prompts), budget: budget, trace: ToolTrace(), locks: AppLocks(),
               running: { [frontmost ? RunningApp(name: alpha.name, bundleID: alpha.bundleID, pid: alpha.pid, frontmost: true) : alpha, beta] + extra }, probe: probe ?? { _, _ in facts }, landing: landing, realPointer: { realPointer }, seesImages: { seesImages }, chromium: chromium, wake: wake, comeForward: comeForward, pulse: pulse, audit: audit, displays: displays, windowOwner: windowOwner)
}

private let screen = DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 25, width: 1440, height: 875), scale: 2)

private func said(_ reply: String) -> String { ActionVerdict.parse(reply)?["summary"]?.string ?? reply }
private func wasRefused(_ reply: String) -> Bool { ActionVerdict.parse(reply)?["effect"] == .string("refused") }
private func effect(_ reply: String) -> String? { ActionVerdict.parse(reply)?["effect"]?.string }
private func hint(_ reply: String) -> String? { ActionVerdict.parse(reply)?["hint"]?.string }

/// The token a read minted for the row with this label.
private func token(_ label: String, in read: String) -> String {
    read.split(separator: "\n").lazy.map { $0.components(separatedBy: " | ") }.first { $0.count > 2 && SnapshotRow.isToken($0[0]) && ($0[2].hasPrefix(label) || ($0.count > 3 && $0[2].hasPrefix("@") && $0[3].hasPrefix(label))) }?[0] ?? "missing-\(label)"
}

/// Every row of the window again. An act ends with a read that lists only what changed, so the tokens it retired are replaced by reading whole.
@MainActor private func relook(_ control: AppControl, app: String = "com.t.alpha") async throws -> String {
    try await control.execute(ComputerAction(action: .get_window_state, app: app, page: 1))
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
    for operation in [ComputerOperation.click, .type, .set_value, .press_key, .menu, .scroll, .drag] {
        let output = try await read.call(arguments: ComputerAction(action: operation, app: "com.t.alpha", element_token: "Save", text: "wrong"))
        #expect(output.text.contains("read_only_boundary"))
    }
    let meter = WorkerToolBudget(limit: 12)
    meter.readOnly = true
    let worker = WorkerTool(base: ComputerTool(control: control), budget: meter)
    #expect(try await worker.call(arguments: ComputerAction(action: .click, app: "com.t.alpha", element_token: "Save")).text.contains("read_only_boundary"))
    let sent = await world.tools
    #expect(sent.isEmpty && prompts.action.isEmpty)
    #expect(try await read.call(arguments: ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "Save")).text.contains("Save"))
}

@Test @MainActor func inputGoesOnlyToTheAppOfTheLastReadAndEveryActIsServedInTurn() async throws {
    let world = World(saveButton)
    let control = rig(world)
    var looks: [String: String] = [:]
    for app in ["com.t.alpha", "com.t.beta"] { looks[app] = try await control.execute(ComputerAction(action: .get_window_state, app: app)) }
    let alphaLook = looks["com.t.alpha"] ?? "", betaLook = looks["com.t.beta"] ?? ""
    async let a = control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: alphaLook)))
    async let b = control.execute(ComputerAction(action: .click, app: "com.t.beta", element_token: token("Save", in: betaLook)))
    let (first, second) = try await (a, b)
    #expect(wasRefused(first) && code(first) == "target_mismatch" && ActionVerdict.parse(first)?["next_call"]?["app"] == .string("com.t.alpha"), "the last read was Beta: \(first)")
    #expect(said(second).hasPrefix("Done: click"), "\(second)")
    #expect(await world.calls("click").count == 1, "nothing was sent to the app that was not the target")
    await world.resetPeaks()
    async let c = control.execute(ComputerAction(action: .press_key, app: "com.t.beta", keys: "tab"))
    async let d = control.execute(ComputerAction(action: .press_key, app: "com.t.beta", keys: "tab"))
    _ = try await (c, d)
    let peaks = (await world.peak, await world.peakPerPid)
    #expect(peaks == (1, 1), "acts are served one call at a time")
}

@Test @MainActor func everyAppKeepsOneSessionAndNoTwoShareOne() async throws {
    let world = World(saveButton)
    let control = rig(world)
    for app in ["com.t.alpha", "com.t.beta", "com.t.alpha"] {
        _ = try await control.execute(ComputerAction(action: .get_window_state, app: app))
        _ = try await control.execute(ComputerAction(action: .click, app: app, element_token: "Save"))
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

@Test @MainActor func aModelThatSeesImagesGetsTheLookAsASmallJPEGInTheClickSpace() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let text = try await rig(world).executeWithImage(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(text.image == nil)
    let blind = rig(world, seesImages: false)
    #expect(try await blind.executeWithImage(ComputerAction(action: .get_window_state, app: "com.t.alpha")).image == nil)
    let result = try await rig(world, seesImages: true).executeWithImage(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let image = try #require(result.image)
    #expect(image.count <= ImageBudget.maxAttachedBytes && image.prefix(2) == Data([0xFF, 0xD8]))
    #expect(result.text.contains("Screenshot attached, 400x300 px"))
    #expect(await world.calls("get_window_state").last?["max_image_dimension"] == .number(0), "one native capture serves both the text read and the model's copy")
}

@Test @MainActor func aTreeWithNoTextRowsIsReadFromPixelsAndAModelWithoutImagesStillGetsAScreenshotForIt() async throws {
    let world = World([World.Node(role: "AXButton", label: "Reload"), World.Node(role: "AXTextField", label: "Address")])
    await world.capturesScreenshots()
    let text = try await rig(world, seesImages: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(text.contains("Reload") && text.contains("No screen text recognised."), "\(text)")
    #expect(await world.calls("get_window_state").last?["include_screenshot"] == .bool(true))

    let withText = World(saveButton)
    await withText.capturesScreenshots()
    let healthy = try await rig(withText, seesImages: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!healthy.contains("screen text") && !healthy.contains("Screen text"), "\(healthy)")
    #expect(await withText.calls("get_window_state").allSatisfy { $0["include_screenshot"] == .bool(false) })
}

@Test @MainActor func aWindowWithManyControlsButNoTextRowsIsNotReadFromPixels() async throws {
    let world = World((0..<8).map { World.Node(role: "AXButton", label: "Tool \($0)") })
    await world.capturesScreenshots()
    let text = try await rig(world, seesImages: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!text.contains("screen text") && !text.contains("Screen text"), "\(text)")
    #expect(await world.calls("get_window_state").allSatisfy { $0["include_screenshot"] == .bool(false) }, "no screenshot was taken only to feed Vision")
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

@Test @MainActor func aWindowTheTreeCoversIsNeverReadFromTheScreenAndPerceiveIsRefusedWithNoVisionForABlindModel() async throws {
    let page = (0..<20).map { World.Node(role: "AXStaticText", label: "Paragraph \($0)") }
    let wide = World(page)
    await wide.capturesScreenshots()
    await wide.resizeWindow(to: 6_000)
    let covered = try await rig(wide, seesImages: true).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!covered.contains("screen text") && !covered.contains("Screen text"), "the model's copy is small, but the rows already carry the text: \(covered)")

    let asked = try await rig(wide, seesImages: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", perceive: true))
    #expect(wasRefused(asked) && code(asked) == "no_vision", "a model that cannot see is refused the vision marks with a typed code: \(asked)")
}

@Test @MainActor func aLongWindowIsReadInPagesOfOneSnapshotAndALaterPageNeedsNoNewRead() async throws {
    let world = World((0..<400).map { World.Node(role: "AXButton", label: "Item \($0)") })
    let control = rig(world)
    let first = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(first.contains("s00000001:0 | button | Item 0") && !first.contains("Item 150"), "\(first.suffix(400))")
    #expect(first.contains("page 1 of 3") && first.contains("Pass page 2"))
    let reads = await world.calls("get_window_state").count
    let second = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", page: 2))
    #expect(second.contains("s00000001:150 | button | Item 150") && !second.contains("Item 0 ") && second.contains("page 2 of 3"), "\(second.suffix(400))")
    #expect(await world.calls("get_window_state").count == reads, "page 2 comes from the snapshot already read, so its tokens stay valid")
    let past = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", page: 9))
    #expect(past.contains("Page 9 is past the end") && past.contains("3 pages"))
    let click = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:200"))
    #expect(!wasRefused(click), "a token from page 2 is as good as one from page 1: \(click)")
}

@Test @MainActor func placeholderArgumentsAreTakenAsAbsentNotAsATokenOrAQuery() async throws {
    let control = rig(World(saveButton))
    let read = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "None", keys: "null", x: 0, y: 0))
    #expect(read.contains("Save") && !read.contains("No element row matches"), "\(read)")
    let press = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: read), text: "undefined", keys: "nil", x: 0, y: 0))
    #expect(!wasRefused(press), "\(press)")
    let none = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "none", text: "none"))
    #expect(!said(none).contains("invalid_element_token") && ActionVerdict.parse(none)?["error_code"]?.string != "invalid_element_token", "an element left as none types into the focused field: \(none)")
}

@Test @MainActor func everyActionIsAuditedWithItsVerdictAndTypedTextIsOnlyCounted() async throws {
    let rows = OSAllocatedUnfairLock(initialState: [String]())
    let audit: AppControl.Audit = { action, summary, risk in
        rows.withLock { $0.append("\(action) \(risk.rawValue) | \(summary)") }
        return { result in rows.withLock { $0.append("done | \(result)") } }
    }
    let control = rig(World(saveButton), audit: audit)
    _ = try await control.execute(ComputerAction(action: .apps))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    _ = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: "hunter2 hunter2"))
    let log = rows.withLock { $0 }
    #expect(log.count == 6, "apps is not audited, the other three each open and close a row: \(log)")
    #expect(log[0].hasPrefix("get_window_state read | get_window_state app=Alpha") && log[1].hasPrefix("done | effect=read ") && log[1].contains("ms="), "\(log)")
    #expect(log[2] == "click system | click app=Alpha element=AXButton \"Save\"", "\(log)")
    #expect(log[3].hasPrefix("done | effect=") && log[3].contains("route="), "\(log)")
    #expect(log[4].contains("element=AXTextArea \"Body\"") && log[4].contains("text=15 chars") && !log[4].contains("hunter2"), "typed text never reaches the log: \(log)")
}

// MARK: Batches

private func stepLines(_ reply: String) -> [String] { reply.split(separator: "\n").map(String.init).filter { $0.hasPrefix("[") && $0.contains("/") && $0.contains("]") } }
/// ok, FAILED or not run, per step, from the `[i/N] op: ...` lines.
private func outcomes(_ reply: String) -> [String] {
    stepLines(reply).map { $0.contains(": FAILED") ? "FAILED" : $0.hasSuffix(": not run") ? "not run" : "ok" }
}

@Test @MainActor func aBatchRunsEveryStepInOrderAndListsEachOne() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .click, element_token: "s00000001:0"), ComputerStep(action: .type, element_token: "s00000001:1", text: "hi"),
                                                                                                    ComputerStep(action: .press_key, keys: "return")]))
    #expect(stepLines(reply) == ["[1/3] click: ok", "[2/3] type: ok", "[3/3] press_key: ok"], "\(reply)")
    #expect(ActionVerdict.parse(reply)?["effect"]?.string == "confirmed" && ActionVerdict.parse(reply)?["stopped_at"] == .null)
    #expect(await world.tools.filter { ["click", "type_text", "press_key"].contains($0) } == ["click", "type_text", "press_key"])
}

@Test @MainActor func aBatchStopsAtTheFirstRefusalAndSaysWhatRanAndWhatDidNot() async throws {
    let world = World(saveButton)
    await world.setOverride { tool, _ in tool == "click" ? World.refusal("background_unavailable") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .type, element_token: "s00000001:1", text: "a"), ComputerStep(action: .click, element_token: "s00000001:0"),
                                                                                                    ComputerStep(action: .press_key, keys: "return"), ComputerStep(action: .press_key, keys: "tab")]))
    #expect(outcomes(reply) == ["ok", "FAILED", "not run", "not run"], "\(reply)")
    #expect(stepLines(reply)[1].hasPrefix("[2/4] click: FAILED: ") && stepLines(reply)[3] == "[4/4] press_key: not run", "\(reply)")
    let verdict = try #require(ActionVerdict.parse(reply))
    #expect(verdict["effect"]?.string == "partial" && verdict["stopped_at"] == .number(1) && verdict["error_code"]?.string == "background_unavailable", "\(reply)")
    #expect(verdict["summary"]?.string == "Batch stopped at steps[1] (click). Completed 1 of 4; 2 not run. Completed steps were sent and are not undone; read the window below before anything else.", "\(reply)")
    #expect(verdict["next_call"] == .null && verdict["hint"]?.string?.contains("delivery_mode") != true && hint(reply)?.contains("the window below") == true, "the window is attached, so the stop points below and not at a read: \(reply)")
    #expect(await world.calls("press_key").isEmpty, "nothing after the refusal was sent")
}

@Test @MainActor func aRefusalOfTheFirstStepIsRefusedOutrightAndReadsNothing() async throws {
    let world = World(saveButton)
    await world.setOverride { tool, _ in tool == "click" ? World.refusal("background_unavailable") : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .click, element_token: "s00000001:0"), ComputerStep(action: .press_key, keys: "return")]))
    #expect(ActionVerdict.parse(reply)?["effect"]?.string == "refused" && outcomes(reply) == ["FAILED", "not run"], "\(reply)")
    #expect(ActionVerdict.parse(reply)?["summary"]?.string?.hasPrefix("Batch stopped at steps[0] (click). Completed 0 of 2; 1 not run.") == true, "\(reply)")
    #expect(await world.calls("get_window_state").count == 1, "nothing was sent, so the window is not read again")
}

@Test @MainActor func aBatchStopsBeforeAnElementStepWhenAWindowOpenedAndWhenItsTokenWentStale() async throws {
    let opens = World(saveButton)
    await opens.opensSecondWindowOnAction()
    let control = rig(opens)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .click, element_token: "s00000001:0"), ComputerStep(action: .click, element_token: "s00000001:1")]))
    #expect(outcomes(reply) == ["ok", "not run"] && ActionVerdict.parse(reply)?["stop_reason"]?.string == "ui_changed" && ActionVerdict.parse(reply)?["stopped_at"] == .number(1), "\(reply)")
    #expect(ActionVerdict.parse(reply)?["summary"]?.string?.hasPrefix("Batch stopped before steps[1] (click): a window opened or closed. Completed 1 of 2; 1 not run.") == true, "\(reply)")
    #expect(await opens.calls("click").count == 1)

    let stale = World(saveButton)
    let again = rig(stale)
    _ = try await again.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await again.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", amount: 50))
    let old = try await again.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .press_key, keys: "tab"), ComputerStep(action: .click, element_token: "s00000001:0")]))
    #expect(outcomes(old) == ["ok", "FAILED"] && ActionVerdict.parse(old)?["error_code"]?.string == "stale_element", "\(old)")
    #expect(await stale.calls("click").isEmpty)
}

@Test @MainActor func aBatchHoldsOnlyActsAndIsRefusedWholeWithEveryProblemNamedAtOnce() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let limit = AppControl.batchLimit
    let full = (0..<limit).map { _ in ComputerStep(action: .press_key, keys: "tab") }
    #expect(outcomes(try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: full))).count == limit)
    let over = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: full + [ComputerStep(action: .press_key, keys: "tab")]))
    #expect(wasRefused(over) && ActionVerdict.parse(over)?["error_code"]?.string == "invalid_argument" && hint(over)?.contains("at most \(limit)") == true, "\(over)")
    let bad = [ComputerStep(action: .press_key, keys: "tab"), ComputerStep(action: .get_window_state), ComputerStep(action: .click), ComputerStep(action: .type, element_token: "Save", text: "x"), ComputerStep(action: .press_key, keys: "banana split")]
    let all = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", element_token: "s00000001:0", steps: bad))
    let told = hint(all) ?? ""
    #expect(wasRefused(all) && said(all).contains("5 problems"), "\(all)")
    for needle in ["steps[1] (get_window_state) cannot be a step", "steps[2] (click): click needs an element_token", "steps[3] (type): element_token \"Save\" is not an element_token", "steps[4] (press_key): keys \"banana split\"", "outside steps"] {
        #expect(told.contains(needle), "\(needle) in \(told)")
    }
    #expect(await world.calls("press_key").count == limit, "a refused batch sent nothing")
}

@Test @MainActor func aStepThatNamesNoAppOrWindowTakesTheBatchsAndOneThatNamesItsOwnKeepsIt() async throws {
    let batch = ComputerAction(action: .wait, app: "com.t.alpha", window: 7, steps: [])
    let inherits = ComputerStep(action: .press_key, keys: "tab").asAction(in: batch)
    #expect(inherits.appName == "com.t.alpha" && inherits.windowNumber == 7)
    let own = ComputerStep(action: .press_key, app: "com.t.beta", window: 9, keys: "tab").asAction(in: batch)
    #expect(own.appName == "com.t.beta" && own.windowNumber == 9)
    let spelled = ComputerStep(action: .press_key, app: " COM.T.Alpha ", keys: "tab").asAction(in: batch)
    #expect(spelled.windowNumber == 7, "the same app in other case or with spaces is the batch's app")
    let junk = ComputerStep(action: .press_key, app: "none", window: 0, keys: "tab").asAction(in: batch)
    #expect(junk.appName == "com.t.alpha" && junk.windowNumber == 7, "a placeholder is no name")
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .wait, steps: [ComputerStep(action: .press_key, app: "com.t.alpha", keys: "tab")]))
    #expect(outcomes(reply) == ["ok"], "a batch that names no app still runs on the one a step names or the last read: \(reply)")
}

@Test @MainActor func aBatchEndsWithTheWindowReadOnceAndItsStepsReadNothing() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let result = try await control.executeWithImage(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .click, element_token: "s00000001:0"), ComputerStep(action: .click, element_token: "s00000001:1")]))
    #expect(outcomes(result.text) == ["ok", "ok"] && result.text.contains("The window after the action;") && result.image != nil, "\(result.text)")
    #expect(await world.calls("get_window_state").count == 2, "the look before the batch and one read after it")
}

@Test @MainActor func aBatchSettlesOnceAtTheEndWhenNoLaterStepNamesAnElement() async throws {
    let polls = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(World(saveButton), pulse: { _ in polls.withLock { $0 += 1 }; return (busy: false, hash: 1) })
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    polls.withLock { $0 = 0 }
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
    let single = polls.withLock { $0 }
    polls.withLock { $0 = 0 }
    _ = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: (0..<3).map { _ in ComputerStep(action: .press_key, keys: "tab") }))
    #expect(single > 0 && polls.withLock { $0 } == single, "one settle for the three steps")
}

@Test @MainActor func everyStepOfABatchIsAuditedAndTypedTextIsOnlyCounted() async throws {
    let rows = OSAllocatedUnfairLock(initialState: [String]())
    let audit: AppControl.Audit = { action, summary, risk in
        rows.withLock { $0.append("\(action) | \(summary)") }
        return { result in rows.withLock { $0.append("done | \(result)") } }
    }
    let control = rig(World(saveButton), audit: audit)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    rows.withLock { $0.removeAll() }
    _ = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .type, element_token: "s00000001:1", text: "hunter2 hunter2"), ComputerStep(action: .press_key, keys: "return")]))
    let log = rows.withLock { $0 }
    #expect(log.count == 4 && log[0].hasPrefix("type | type app=Alpha") && log[0].contains("text=15 chars") && !log[0].contains("hunter2") && log[2].hasPrefix("press_key |"), "\(log)")
    #expect(log[1].hasPrefix("done | effect=confirmed") && log[3].hasPrefix("done | effect=confirmed"), "\(log)")
}

@Test func aBatchIsNeverAnObservationOrARepeatableRead() {
    let batch = ComputerAction(action: .get_window_state, steps: [ComputerStep(action: .click)])
    #expect(!batch.isObservation && batch.kind == "batch" && !ComputerTool(control: { throw CancellationError() }).isReadOnly(ComputerAction(action: .scroll, steps: [ComputerStep(action: .click)])))
    #expect(ComputerAction(action: .get_window_state, steps: []).isObservation, "an empty list is no batch")
}

@Test @MainActor func aQueryThatMatchesNoRowIsSaidSoAndReadFromTheScreenAndMatchingRowsLeadWithinTheAmount() async throws {
    let page = (0..<30).map { World.Node(role: "AXStaticText", label: $0 % 5 == 2 ? "Swift row \($0)" : "Row \($0)") }
    let world = World(page)
    await world.capturesScreenshots()
    let none = try await rig(world, seesImages: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "zebra"))
    #expect(none.contains("No element row matches \"zebra\"") && none.contains("No screen text recognised."), "\(none)")
    #expect(await world.calls("get_window_state").contains { $0["include_screenshot"] == .bool(true) }, "a screenshot was taken to read it")

    let hits = try await rig(world, seesImages: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "swift", amount: 5))
    let rowLines = hits.split(separator: "\n").filter { $0.hasPrefix("s0") && $0.contains("|") }
    #expect(rowLines.count == 5 && rowLines.allSatisfy { $0.contains("Swift row") } && hits.contains("matching \"swift\" first"), "\(hits)")
    #expect(!hits.contains("screen text"), "a matched query needs no OCR")
}

@Test @MainActor func launchUsesTheDriversLaunchAndItsOwnSession() async throws {
    let world = World(saveButton)
    let reply = try await rig(world).execute(ComputerAction(action: .launch, app: "com.t.gamma"))
    let launches = await world.calls("launch_app")
    #expect(launches.count == 1 && launches[0]["bundle_id"] == .string("com.t.gamma") && launches[0]["session"]?.string?.hasPrefix("rick-gamma-") == true)
    #expect(reply.contains("launched Gamma (pid 301)"))
    #expect(await !world.tools.contains("click"))
}

@Test @MainActor func aMenuWithoutAShortcutIsChosenInTheBackgroundThroughTheDriver() async throws {
    let world = World([])
    let prompts = ConsentLog()
    let done = try await rig(world, prompts: prompts).execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New"))
    #expect(said(done) == "Done: menu File > New" && effect(done) == "confirmed" && ActionVerdict.parse(done)?["delivery"] == nil, "\(done)")
    let calls = await world.calls("invoke_menu")
    #expect(calls.count == 1 && calls[0]["path"] == .array([.string("File"), .string("New")]) && calls[0]["pid"] == .number(101) && calls[0]["window_id"] == .number(11))
    #expect(await !world.tools.contains("hotkey"))
}

@Test @MainActor func aMenuShortcutGoesOutAsAHotkeyWithNoElementTarget() async throws {
    let world = World([])
    let done = try await rig(world).execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New", keys: "cmd+n"))
    #expect(said(done).hasPrefix("Done: menu File > New by shortcut cmd+n"))
    let keys = await world.calls("hotkey")
    #expect(keys.count == 1 && keys[0]["keys"] == .array([.string("cmd"), .string("n")]) && keys[0]["element_token"] == nil)
    #expect(keys[0]["pid"] == .number(101) && keys[0]["window_id"] == .number(11) && keys[0]["delivery_mode"] == nil)
    #expect(await !world.tools.contains("invoke_menu"))
}

@Test @MainActor func aStaleTokenIsNeverMatchedAgainByLabelOrResent() async throws {
    for nodes in [[World.Node(role: "AXButton", label: "Save")], [World.Node(role: "AXButton", label: "Save"), World.Node(role: "AXButton", label: "Save")]] {
        let world = World(nodes)
        await world.setOverride { tool, _ in tool == "click" ? World.refusal("stale_element") : nil }
        let control = rig(world)
        let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "Save"))
        let reads = await world.calls("get_window_state").count
        let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
        #expect(wasRefused(reply) && code(reply) == "stale_element" && hint(reply)?.contains("get_window_state, then use an element_token from it") == true, "\(reply)")
        #expect(ActionVerdict.parse(reply)?["next_call"]?["action"] == .string("get_window_state"), "\(reply)")
        let after = (clicks: await world.calls("click").count, reads: await world.calls("get_window_state").count)
        #expect(after.clicks == 1 && after.reads == reads, "\(nodes.count) rows: the refused click was the only one, and no narrow look chose a row by its label")
    }
}

private final class Counter: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)
    func next() -> Int { value.withLock { $0 += 1; return $0 } }
}

@Test @MainActor func destructiveSecureAndDeniedActionsDoNotRun() async throws {
    let world = World([World.Node(role: "AXButton", label: "Delete Account"), World.Node(role: "AXTextField", label: "Name")])
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let delete = token("Delete Account", in: look)
    let done = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: delete))
    #expect(said(done).hasPrefix("Done: click") && prompts.action.count == 1, "a destructive label asks every time")
    let again = try await relook(control)
    let (delete2, name) = (token("Delete Account", in: again), token("Name", in: again))
    prompts.answer = false
    let denied = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: delete2))
    #expect(wasRefused(denied) && code(denied) != "stale_element", "\(denied)")
    let after = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: name, text: "x"))
    #expect(!wasRefused(after), "a declined delete does not block the approved app")

    let secure = rig(world, facts: FieldFacts(secure: true, textual: true))
    let secureName = token("Name", in: try await secure.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha")))
    let typed = try await secure.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: secureName, text: "hunter2"))
    #expect(wasRefused(typed) && said(typed).contains("secure"), "\(typed)")
    #expect(await world.calls("type_text").count == 1, "only the non-secure field was typed into")
}

@Test @MainActor func anActReportsWhatChangedAndAnyNewWindow() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "Save"))
    await world.opensSecondWindowOnAction()
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(ActionVerdict.parse(reply)?["new_windows"]?.array == [.string("\"Save\" (id 12)")], "\(reply)")
    let wide = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 11, page: 1))
    #expect(wide.contains("s") && wide.contains("| button | Save"))
}

@Test @MainActor func requestsUseTheDriversRealArgumentNames() throws {
    func request(_ op: AppControl.Op, _ action: ComputerAction, token: String? = "s0000002a:14", capture: String? = "c1") throws -> AppControl.Call {
        try AppControl.request(op, action, token: token, pid: 5, window: 11, session: "rick-a-5", capture: capture)
    }
    #expect(try request(.click, ComputerAction(action: .click)).args["element_token"] == .string("s0000002a:14"))
    let pixel = try request(.click, ComputerAction(action: .click, x: 10, y: 20), token: nil)
    #expect(pixel.args["capture_id"] == .string("c1") && pixel.args["pid"] == .number(5) && pixel.args["window_id"] == .number(11))
    #expect(try request(.hotkey, ComputerAction(action: .hotkey, keys: "cmd+s"), token: nil).tool == "hotkey")
    #expect(try request(.hotkey, ComputerAction(action: .hotkey, keys: "cmd+s"), token: nil).args["keys"] == .array([.string("cmd"), .string("s")]))
    #expect(try request(.hotkey, ComputerAction(action: .hotkey, keys: "return"), token: nil).tool == "press_key")
    #expect(try request(.set_value, ComputerAction(action: .set_value, text: "v")).tool == "set_value")
    #expect(try request(.type, ComputerAction(action: .type, text: "hi")).args["delivery_mode"] == nil)
    #expect(try request(.set_value, ComputerAction(action: .set_value, text: "v")).args["delivery_mode"] == nil, "a value is set through accessibility")
    #expect(throws: NotPerformed.self) { try request(.click, ComputerAction(action: .click, x: 1, y: 1), token: nil, capture: nil) }
    #expect(try request(.type, ComputerAction(action: .type, text: "a\nb\tc")).args["text"] == .string("a\nb\tc"), "newlines and tabs reach the driver as typed")
    #expect(throws: NotPerformed.self) { try request(.scroll, ComputerAction(action: .scroll, text: "sideways")) }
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

@Test func aDiffReadMarksTheRowsTheDriverSaysAreTheSheetsAndAChangedRowKeepsTheMarkItHad() {
    let diff = RowDiff(text: "+ [5] AXButton \"Cancel\"\n+ [6] AXButton \"Elsewhere\"\n~ [2] AXTextField = \"notes\"", snapshot: "s0000000b", sheet: [2, 5])
    #expect(diff.added.map(\.inSheet) == [true, false] && diff.changed.map(\.inSheet) == [true])
    let base = LookSnapshot(id: "s0000000a", window: 11, rows: [SnapshotRow(token: "s0000000a:2", role: "AXTextField", label: "Name", index: 2, inSheet: true)], partial: false)
    let next = base.promoted(to: "s0000000b", by: RowDiff(text: "~ [2] AXTextField = \"notes\"", snapshot: "s0000000b"))
    #expect(next?.rows.map(\.inSheet) == [true], "a diff that does not say which rows are the sheet's leaves the ones the read before it knew")
}

@Test @MainActor func anActSendsTheTokenAsIssuedAndEndsWithTheWindowReadAgainSoTheNextActNeedsTheNewTokens() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let first = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(said(first).hasPrefix("Done: click") && first.contains("The window after the action; its element_tokens replace the earlier ones:"), "\(first)")
    #expect(await world.calls("click")[0]["element_token"] == .string(token("Save", in: look)), "the token goes out as issued")
    let reads = await world.calls("get_window_state")
    #expect(reads.count == 2 && reads[0]["since"] == nil && reads[0]["tree_format"] == .string("elements"), "the first read is whole")
    #expect(reads[1]["since"] == .string("latest") && reads[1]["tree_format"] == nil && first.contains("Only what changed since snapshot") && first.contains("nothing changed"), "the read after the act lists only the changes: \(first)")
    let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Body", in: look), text: "hi"))
    #expect(wasRefused(typed) && code(typed) == "stale_element", "the read after the act replaced the earlier tokens: \(typed)")
    #expect(await world.calls("type_text").isEmpty)
}

@Test @MainActor func everyActReturnsTheWindowPictureForAModelThatSeesImagesAndOnlyRowsForOneThatDoesNot() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let seeing = rig(world, seesImages: true)
    let look = try await seeing.executeWithImage(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let act = try await seeing.executeWithImage(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look.text)))
    let image = try #require(act.image, "the act returned no picture: \(act.text)")
    #expect(image.prefix(2) == Data([0xFF, 0xD8]) && act.text.contains("Screenshot attached") && act.text.contains("Only what changed since snapshot"), "\(act.text)")
    let repeatRead = try await seeing.executeWithImage(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(repeatRead.image != nil && repeatRead.text.contains("Only what changed since snapshot"), "a repeat read lists the changes and still shows the window: \(repeatRead.text)")

    let blindWorld = World(saveButton)
    await blindWorld.capturesScreenshots()
    let blind = rig(blindWorld, seesImages: false)
    let first = try await blind.executeWithImage(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let after = try await blind.executeWithImage(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: first.text)))
    #expect(after.image == nil && after.text.contains("The window after the action") && after.text.contains("nothing changed") && !after.text.contains("Screenshot attached"), "\(after.text)")
    #expect(await blindWorld.calls("get_window_state").allSatisfy { $0["include_screenshot"] == .bool(false) }, "no picture is asked for")
}

@Test @MainActor func aClickThatClosesTheWindowReadsNoOtherInItsPlaceAndAWindowThatCannotBeReadIsSaid() async throws {
    let world = World(saveButton)
    await world.renumbersMainWindowOnAction(to: 12)
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let moved = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(effect(moved) == "confirmed" && !moved.contains("The window after the action") && moved.contains("The window is closed, so no window was read"), "the window the click was aimed at is gone, so no other takes its place: \(moved)")
    #expect(ActionVerdict.parse(moved)?["next_call"]?["action"] == .string("windows"), "\(moved)")

    let broken = World(saveButton)
    await broken.breaksWindowListOnAction()
    let blind = rig(broken)
    let first = try await blind.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let unread = try await blind.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: first)))
    #expect(effect(unread) == "confirmed" && unread.contains("The window could not be read after the action") && unread.contains("Call windows, then get_window_state"), "\(unread)")

    let refused = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "Save"))
    #expect(wasRefused(refused) && !refused.contains("The window after the action"), "a refusal changed nothing, so it reads nothing: \(refused)")
}

@Test @MainActor func aMinimizeIsNotUndoneByTheReadAfterItAndAnActOnAnotherAppReadsNothing() async throws {
    let gamma = RunningApp(name: "Gamma", bundleID: "com.t.gamma", pid: 301)
    let world = World(saveButton)
    let forwarded = Tally()
    let control = rig(world, comeForward: { _, window in forwarded.add(window); return true }, extra: [gamma])
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    await world.lists([World.window(11, "Start Page", pid: 301, onScreen: false, minimized: true, main: true)])
    let minimized = try await control.execute(ComputerAction(action: .window, app: "com.t.gamma", window: 11, text: "minimize"))
    #expect(!minimized.contains("The window after the action") && forwarded.values.isEmpty, "a window of an app that is not the target is not read: \(minimized)")
    #expect(minimized.contains("No window was read after this: Gamma is not the target") && minimized.contains("Call get_window_state on Gamma"), "the reply says what to call instead of pointing at a window that is not there: \(minimized)")
    let kept = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "minimize"))
    #expect(kept.contains("is minimized") && kept.contains("no window was read") && forwarded.values.isEmpty, "the read after an act never brings a window forward: \(kept)")
}

@Test @MainActor func readsAreFreeAndOnlyActsAndBatchesSpendTheTurnsCalls() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true, budget: ComputerBudget(calls: 1))
    var look = ""
    for _ in 0..<5 {
        look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        #expect(!wasRefused(look), "\(look)")
    }
    for read in [ComputerAction(action: .apps), ComputerAction(action: .windows, app: "com.t.alpha"), ComputerAction(action: .wait, app: "com.t.alpha", amount: 1),
                 ComputerAction(action: .zoom, app: "com.t.alpha", x: 20, y: 20, end_x: 200, end_y: 200)] {
        let reply = try await control.execute(read)
        #expect(!(ActionVerdict.parse(reply)?["error_code"]?.string == "not_performed" && reply.contains("report progress")), "\(read.action): \(reply)")
    }
    let fresh = try await relook(control)
    let act = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: fresh)))
    #expect(effect(act) == "confirmed", "the one call of the turn: \(act)")
    let second = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
    #expect(wasRefused(second) && second.contains("report progress"), "the second act is over the limit: \(second)")
    let read = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!wasRefused(read), "a read still works once the acts are spent: \(read)")
}

@Test func theComputerToolHasNoCaptureAfterAndEveryActReturnsTheWindow() throws {
    let schema = try #require(String(data: JSONEncoder().encode(ComputerAction.generationSchema), encoding: .utf8))
    #expect(!schema.contains("capture_after"))
    let text = ComputerTool(control: { throw CancellationError() }).description
    #expect(!text.contains("capture_after") && text.contains("then the window as it is now") && !text.contains("\u{2014}"))
}

@Test func typingThatStoppedPartwayTellsTheModelNotToRetypeTheWholeString() throws {
    let report = ActionReport(result(["effect": .string("refused"), "reason": .string("user_took_over"), "delivered_chars": .number(7), "requested_chars": .number(40)], error: true))
    let reply = try #require(ActionVerdict.parse(report.verdict("type", next: nil)))
    #expect(reply["effect"]?.string == "partial" && reply["error_code"]?.string == "partial_input")
    let partial = try #require(report.partial)
    #expect(partial == ActionReport.PartialTyping(delivered: 7, total: 40, cause: "the user took over"))
    let typing = AppControl.partialTyping(partial)
    #expect(typing.hint.hasPrefix("Typing stopped after 7 of 40 characters. Do not retype the whole string; it would append to the 7 already typed.") && typing.hint.contains("in the window below"), "\(typing.hint)")
    #expect(typing.said == "Typing stopped after 7 of 40 characters because the user took over.")
    let unasked = ActionReport(result(["effect": .string("refused"), "delivered_chars": .number(3)], error: true)).partial
    #expect(unasked == ActionReport.PartialTyping(delivered: 3, total: nil, cause: "the app lost the front"))
    #expect(unasked.map { AppControl.partialTyping($0).hint.hasPrefix("Typing stopped after 3 characters. Do not retype") } == true)
    let fewer = ActionReport(result(["effect": .string("refused"), "delivered_chars": .number(9), "requested_chars": .number(5)], error: true)).partial
    #expect(fewer?.total == nil, "a total below what was delivered is not a total")
}

@Test @MainActor func aTypeThatStopsPartwayAnswersWithThatHintAndTheWindowAfterIt() async throws {
    let world = World(saveButton)
    await world.setOverride { tool, _ in tool == "type_text" ? World.refusal("user_took_over") : nil }
    await world.setOverride { tool, _ in
        tool == "type_text" ? .object(["isError": .bool(true), "structuredContent": .object(["effect": .string("refused"), "reason": .string("user_took_over"), "delivered_chars": .number(4), "requested_chars": .number(11)]), "content": .array([])]) : nil
    }
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Body", in: look), text: "hello world"))
    #expect(effect(reply) == "partial" && hint(reply)?.contains("Typing stopped after 4 of 11 characters. Do not retype the whole string; it would append to the 4 already typed.") == true, "\(reply)")
    #expect(said(reply).contains("Typing stopped after 4 of 11 characters") && reply.contains("The window after the action"), "\(reply)")
}

// MARK: Input checks

private let menuNodes = [World.Node(role: "AXMenuBarItem", label: "File"), World.Node(role: "AXMenuItem", label: "Save", parent: 0)]

@Test @MainActor func aMenuShortcutFallbackGetsTheChecksOfAKeyPress() async throws {
    let world = World(menuNodes)
    await world.setOverride { tool, _ in tool == "invoke_menu" ? World.refusal("background_unavailable") : nil }
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts)
    let sent = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > Save", keys: "cmd+delete"))
    #expect(said(sent).hasPrefix("Done: menu File > Save by shortcut") && prompts.action.count == 1 && prompts.action[0].contains("shortcut CMD+DELETE"))
    prompts.answer = false
    let refused = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > Save", keys: "cmd+delete"))
    #expect(wasRefused(refused) && prompts.action.count == 2)
    #expect(await world.calls("hotkey").count == 1, "the declined shortcut was not sent")

    let secure = rig(world, probe: { _, _ in FieldFacts(secure: true) })
    let blocked = try await secure.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > Save", keys: "cmd+s"))
    #expect(wasRefused(blocked) && blocked.contains("shortcut: Keyboard input refused"))
    #expect(await world.calls("hotkey").count == 1)
}

@Test @MainActor func returnAsksWhereItWouldSendOrSubmit() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let sent = try await rig(world, prompts: prompts, facts: FieldFacts(textual: true, singleLine: true, web: true)).execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "return"))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("shortcut RETURN") && said(sent).hasPrefix("Done: press"))
    let quiet = ConsentLog()
    _ = try await rig(world, prompts: quiet, facts: FieldFacts()).execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "return"))
    #expect(quiet.action.isEmpty, "Return outside a text field and a destructive default button needs no prompt")
    #expect(await world.calls("press_key").count == 2)
}

@Test @MainActor func aKeyWithATokenChecksTheElementTheDriverFocusesFirst() async throws {
    let world = World([World.Node(role: "AXTextField", label: "Code")])
    let probed = Probed()
    let control = rig(world, probe: probed.probe { $0 == nil ? FieldFacts(textual: true) : FieldFacts(secure: true, textual: true) })
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", element_token: "s00000001:0", keys: "a"))
    #expect(wasRefused(reply) && probed.points == [CGPoint(x: 60, y: 25)])
    #expect(await world.calls("press_key").isEmpty)
}

@Test @MainActor func aPixelTypeIsCheckedAtTheClickedPoint() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let probed = Probed()
    let control = rig(world, probe: probed.probe { _ in FieldFacts(secure: true, textual: true) }, seesImages: true)
    let early = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi", x: 100, y: 50))
    #expect(wasRefused(early) && early.contains("screenshot") && probed.points.isEmpty)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi", x: 100, y: 50))
    #expect(wasRefused(reply) && probed.points == [CGPoint(x: 200, y: 100)])
    #expect(await world.calls("type_text").isEmpty)
}

@Test @MainActor func typingWithoutATargetGoesToTheFocusAndIsNeverProvenWhenItIsNotAReadableField() async throws {
    let world = World(saveButton)
    let reply = try await rig(world, facts: FieldFacts()).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi"))
    #expect(said(reply).hasPrefix("Done: type") && effect(reply) == "unverifiable", "\(reply)")
    let typed = try await rig(world).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi"))
    #expect(said(typed).hasPrefix("Done: type"))
    #expect(await world.calls("type_text").count == 2)
}

@Test @MainActor func aSecureRowIsRefusedWhateverTheProbeSays() async throws {
    let world = World([World.Node(role: "AXSecureTextField", label: "Code")])
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    for (op, text, keys) in [(ComputerOperation.set_value, "1234", ""), (.type, "1234", ""), (.press_key, "", "a")] {
        let reply = try await control.execute(ComputerAction(action: op, app: "com.t.alpha", element_token: "s00000001:0", text: text, keys: keys))
        #expect(wasRefused(reply) && said(reply).contains("secure"), "\(op): \(reply)")
    }
    #expect(await world.calls("set_value").isEmpty)
    #expect(await world.calls("type_text").isEmpty)
    #expect(await world.calls("press_key").isEmpty)
}

@Test @MainActor func anEmbeddedTerminalIsGatedLikeATerminalApp() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts, facts: FieldFacts(textual: true, terminal: true))
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Body", in: look), text: "ls -la"))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("Exact text:\nls -la"))
    #expect(ComputerSafety.isShellInput(bundleID: "com.t.editor", node: UINode(role: "AXTextArea", title: "Terminal")))
}

// MARK: Rematching

@Test @MainActor func aLookAlikeAtTheSameIndexIsNeverClicked() async throws {
    let world = World([World.Node(role: "AXButton", label: "Reply"), World.Node(role: "AXButton", label: "Other")])
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Other", in: look)))
    await world.setNodes([World.Node(role: "AXButton", label: "Reply All"), World.Node(role: "AXButton", label: "Other")])
    let later = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", amount: 149))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Reply", in: look)))
    #expect(wasRefused(reply) && code(reply) == "stale_element" && said(reply).contains("stale"), "\(reply)")
    #expect(await world.calls("click").count == 1, "only the click on Other was sent")
    #expect(token("Reply All", in: later) != token("Reply", in: look))
}

@Test @MainActor func aNarrowReadWalksEnoughNodesToCountBeforeItFiltersByQuery() async throws {
    let world = World([World.Node(role: "AXButton", label: "Save")])
    _ = try await rig(world).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "Save", amount: 5))
    #expect(await world.calls("get_window_state").allSatisfy { ($0["max_elements"]?.integer ?? 0) >= 250 }, "the driver counts nodes before it filters by query")
}

// MARK: Reports

@Test func onlyAnErrorThatSentNothingIsReportedAsNotPerformed() {
    let unknown = ActionReport(result(["code": .string("tool_output_invalid"), "execution_state": .string("unknown")], error: true, text: "the tool may have executed"))
    #expect(unknown.outcome == .failed && unknown.sentence("click").hasPrefix("Failed:"))
    #expect(ActionReport(result(["code": .string("delivery_failed")], error: true)).outcome == .failed)
    #expect(ActionReport(result(["code": .string("window_target_not_found")], error: true)).outcome == .refused)
    #expect(ActionReport(result(["refusal": .object(["code": .string("anything")])], error: true)).outcome == .refused)
}

@Test @MainActor func aDeadDriverIsReportedAsEndedNotAsLookAgain() async throws {
    let ended = SoftFailure("Background computer session ended. Start a new turn.")
    let rendered = AppControl.render(ended)
    #expect(wasRefused(rendered) && said(rendered) == "NOT performed: Background computer session ended. Start a new turn" && hint(rendered) == "Nothing was sent. Next: tell the user computer control ended.")
    #expect(hint(AppControl.render(SoftFailure("The computer driver exited. No action was retried.")))?.hasSuffix("Next: tell the user computer control ended.") == true)
    #expect(hint(AppControl.render(SoftFailure("connection closed. It may have partially completed; look before repeating.")))?.hasSuffix("Next: get_window_state, then try the menu bar or a keyboard shortcut.") == true)

    let dying = Dying(base: World(saveButton))
    let control = AppControl(client: dying, consent: consent(ConsentLog()), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(wasRefused(reply) && hint(reply)?.hasSuffix("Next: tell the user computer control ended.") == true, "\(reply)")
}

private struct Dying: DesktopDriverCalling {
    let base: World
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        if name == "click" { throw SoftFailure("Background computer session ended. Start a new turn.") }
        return try await base.call(name, arguments)
    }
    func close() async {}
}

/// Reads of the window that fail while `hung` is set, and how many of them reached the driver.
private final class Hanging: DesktopDriverCalling, @unchecked Sendable {
    let base: World
    private let state = OSAllocatedUnfairLock(initialState: (hung: true, reads: 0))
    init(_ base: World) { self.base = base }
    var hung: Bool { get { state.withLock { $0.hung } } set { state.withLock { $0.hung = newValue } } }
    var reads: Int { state.withLock { $0.reads } }
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        if name == "get_window_state", state.withLock({ $0.reads += 1; return $0.hung }) { throw SoftFailure("The driver returned no snapshot of that window") }
        return try await base.call(name, arguments)
    }
    func close() async {}
}

@Test @MainActor func anAppWhoseReadsFailTwiceInARowIsRefusedWithoutAskingTheDriverUntilOneSucceeds() async throws {
    let hanging = Hanging(World(saveButton))
    let control = rig(hanging)
    let read = ComputerAction(action: .get_window_state, app: "com.t.alpha")
    for _ in 0..<2 { _ = try await control.execute(read) }
    #expect(hanging.reads == 2)
    let third = try await control.execute(read)
    #expect(wasRefused(third) && code(third) == "app_unresponsive" && said(third).contains("Alpha is not answering (2 reads timed out). Do not retry it; tell the user, or work in another app"), "\(third)")
    let act = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(code(act) == "app_unresponsive" && hanging.reads == 2, "acts and reads are refused alike, with no driver call: \(act)")
}

@Test @MainActor func aReadThatSucceedsClearsTheCountOfFailedReads() async throws {
    let hanging = Hanging(World(saveButton))
    let control = rig(hanging)
    let read = ComputerAction(action: .get_window_state, app: "com.t.alpha")
    _ = try await control.execute(read)
    hanging.hung = false
    let fine = try await control.execute(read)
    #expect(!wasRefused(fine), "\(fine)")
    hanging.hung = true
    for _ in 0..<2 { _ = try await control.execute(read) }
    #expect(hanging.reads == 4)
    let refused = try await control.execute(read)
    #expect(code(refused) == "app_unresponsive", "one failure, a success, then two failures: the count started over")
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

@Test @MainActor func aClickOnACoordinatePairLandsOnThatPixel() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let pair = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "107,143"))
    #expect(wasRefused(pair) && code(pair) == "invalid_element_token" && hint(pair)?.contains("get_window_state") == true, "a coordinate pair is not an element_token: \(pair)")
    #expect(await world.calls("click").isEmpty)
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 107, y: 143))
    let sent = await world.calls("click")
    #expect(said(reply).hasPrefix("Done: click") && effect(reply) == "unverifiable" && sent.count == 1 && sent[0]["x"] == .number(107) && sent[0]["y"] == .number(143) && sent[0]["capture_id"] == .string("cap1"), "\(reply)")
}

@Test @MainActor func pixelTypeScrollAndDragCarryTheScreenshotTheyAimedFrom() throws {
    func request(_ op: AppControl.Op, _ action: ComputerAction, capture: String? = "c1") throws -> AppControl.Call {
        try AppControl.request(op, action, token: nil, pid: 5, window: 11, session: "rick-a-5", capture: capture)
    }
    let type = try request(.type, ComputerAction(action: .type, text: "hi", x: 3, y: 4))
    #expect(type.args["capture_id"] == .string("c1") && type.args["x"] == .number(3))
    #expect(try request(.scroll, ComputerAction(action: .scroll, text: "down", x: 3, y: 4)).args["capture_id"] == .string("c1"))
    #expect(try request(.drag, ComputerAction(action: .drag, x: 1, y: 2, end_x: 3, end_y: 4)).args["capture_id"] == .string("c1"))
    for (op, action) in [(AppControl.Op.type, ComputerAction(action: .type, text: "hi", x: 3, y: 4)), (.scroll, ComputerAction(action: .scroll, text: "down", x: 3, y: 4)), (.drag, ComputerAction(action: .drag, x: 1, y: 2, end_x: 3, end_y: 4))] {
        #expect(throws: NotPerformed.self) { try request(op, action, capture: nil) }
    }
}

@Test @MainActor func keysFollowARealClickIntoAPageAccessibilityCannotSee() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots(); await world.setOverride(cgeventReply)
    let blind: AppControl.Probe = { _, _ in nil }
    let control = rig(world, probe: blind, seesImages: true, chromium: { $0 == 101 })

    let early = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "end"))
    #expect(wasRefused(early) && early.contains("could not check the field") && early.contains("click the field with x and y"), "\(early)")
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 110, y: 100))
    #expect(said(click).hasPrefix("Done: click"))
    let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hello rick"))
    let key = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "end"))
    #expect(said(typed).hasPrefix("Done: type") && said(key).hasPrefix("Done: press"), "\(typed) \(key)")
    let sent = await world.calls("type_text") + world.calls("press_key")
    #expect(sent.count == 2 && sent.allSatisfy { $0["delivery_mode"] == nil && $0["element_token"] == nil })

    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", amount: 50))
    let aimed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi", x: 110, y: 100))
    #expect(said(aimed).hasPrefix("Done: type"), "\(aimed)")
    #expect(await world.calls("type_text").last?["capture_id"] == .string("cap1"))
}

@Test @MainActor func keysAfterARealClickStillRefuseWhatAccessibilityShowsOrTheTitleGivesAway() async throws {
    let cases: [(String, AppControl.Probe, Bool)] = [("Doc", { _, _ in FieldFacts(secure: true, textual: true) }, false),
                                                     ("Sign in: enter your password", { _, _ in nil }, false)]
    for (title, probe, _) in cases {
        let world = World(saveButton)
        await world.capturesScreenshots(); await world.setOverride(cgeventReply); await world.setWindowTitle(title)
        let control = rig(world, probe: probe, seesImages: true, chromium: { $0 == 101 })
        _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 110, y: 100))
        let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "secret"))
        #expect(wasRefused(typed) && typed.contains("Keyboard input refused"), "\(title) \(typed)")
        #expect(await world.calls("type_text").isEmpty)
    }
    let other = World(saveButton)
    let reply = try await rig(other, probe: { _, _ in nil }, chromium: { _ in true }).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi"))
    #expect(reply.contains("could not check the field") && reply.contains("ask the user to type it themselves"), "\(reply)")
    let secure = try await rig(other, facts: FieldFacts(secure: true)).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hi"))
    #expect(secure.contains("the field is secure"), "\(secure)")
}

@Test @MainActor func aChromiumAppIsAskedForItsPageTreeOnEveryLookAndOthersAreNot() async throws {
    let asked = Tally()
    let control = rig(World(saveButton), chromium: { $0 == 101 }, wake: { pid in asked.add(Int(pid)); return true })
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.beta"))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(asked.values == [101, 101])
}

@Test @MainActor func aWindowOnAnotherSpaceIsBroughtHereByAnActOnceWhenTheRealPointerIsOn() async throws {
    let world = World(saveButton)
    await world.hideWindow()
    let forwarded = Tally()
    let control = rig(world, comeForward: { pid, window in forwarded.add(Int(pid) * 1000 + window); await world.showWindow(); return true })
    let key = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "a"))
    #expect(said(key).hasPrefix("Done: press") && forwarded.values == [101_011], "a foreground act brings its window: \(key)")
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(look.contains("snapshot") && forwarded.values == [101_011], "a window already here is not brought again")
    await world.hideWindow()
    let again = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "a"))
    #expect(said(again).hasPrefix("Done: press") && forwarded.values.count == 2, "an act brings its window too: \(again)")
}

@Test @MainActor func aReadBringsAWindowFromAnotherSpaceOrAMinimizedOneForward() async throws {
    for hide in [false, true] {
        let world = World(saveButton)
        if hide { await world.minimizeWindow() } else { await world.hideWindow() }
        let forwarded = Tally()
        let control = rig(world, comeForward: { pid, window in forwarded.add(Int(pid) * 1000 + window); await world.showWindow(); return true })
        let front = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        #expect(front.contains("snapshot") && forwarded.values == [101_011], "\(front)")
    }
}

@Test @MainActor func aWindowThatCannotComeToThisSpaceSendsNothingAndSaysWhatTheUserCanDo() async throws {
    for (pointer, forward) in [(false, true), (true, false)] {
        let world = World(saveButton)
        await world.hideWindow()
        let forwarded = Tally()
        let control = rig(world, realPointer: pointer, comeForward: { _, _ in forwarded.add(); return forward })
        for operation in [ComputerOperation.get_window_state, .press_key] {
            let reply = try await control.execute(ComputerAction(action: operation, app: "com.t.alpha", text: "a", keys: "a"))
            let next = hint(reply) ?? ""
            #expect(wasRefused(reply) && reply.contains("another Space") && reply.contains("never acts on a different app") && next.contains("ask the user") && !next.contains("launch"), "\(reply)")
            #expect(pointer ? next.contains("Rick could not put the window on screen") : next.contains("turn on"), "\(reply)")
        }
        let reads = await world.calls("get_window_state"), keys = await world.calls("press_key")
        #expect(reads.isEmpty && keys.isEmpty && forwarded.values.count == (pointer ? 2 : 0))
    }
    let world = World(saveButton)
    await world.hideWindow()
    let stuck = try await rig(world, comeForward: { _, _ in true }).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(wasRefused(stuck) && stuck.contains("Rick could not put the window on screen"), "a window that stays away after coming forward is refused, not read")
}

@Test func aDriverRefusalSpeaksInTheComputerToolsWordsNotTheDrivers() {
    let hint = "Call list_windows for a current window_id, then get_window_state; use the capture_id of that screenshot and an element_token, with max_elements raised."
    let report = ActionReport(result(["code": .string("px_capture_unavailable"), "effect": .string("refused"), "hint": .string(hint), "next_call": .object(["tool": .string("bring_forward")])], error: true))
    for name in ["list_windows", "capture_id", "max_elements"] { #expect(!report.message.contains(name), "\(name)") }
    #expect(report.sentence("click").contains("Call windows for a current window") && report.sentence("click").hasSuffix("Next: launch the app, then get_window_state."))
    #expect(ActionReport(result([:], error: true, text: "get_window_state failed")).message == "get_window_state failed")
}

// MARK: Foreground fallback, aiming, batches and refusals

private func unverifiable(delivering mode: String) -> JSONValue {
    .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string(mode)])]), "content": .array([])])
}

private func menuFailure(_ text: String) -> JSONValue {
    .object(["isError": .bool(true), "structuredContent": .object([:]), "content": .array([.object(["type": .string("text"), "text": .string(text)])])])
}

@Test @MainActor func aMenuItemThatDoesNotExistIsNotRetriedInFront() async throws {
    let world = World([])
    await world.setOverride { name, _ in name == "invoke_menu" ? World.refusal("menu_path_unavailable", hint: "no menu item \"Select Line...\" under Edit") : nil }
    let forwarded = Tally()
    let reply = try await rig(world, comeForward: { _, _ in forwarded.add(); return true }).execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "Edit > Select Line..."))
    #expect(wasRefused(reply) && code(reply) == "menu_path_unavailable" && said(reply).contains("no menu item") && hint(reply)?.contains("get_window_state with the menu's name as text") == true && forwarded.values.isEmpty, "\(reply)")
    #expect(await world.calls("invoke_menu").count == 1)
}

@Test @MainActor func aPixelActWithoutALastScreenshotReturnsOneToAimFromInsteadOfClickingBlind() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    let first = try await control.executeWithImage(ComputerAction(action: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(wasRefused(first.text) && code(first.text) == "px_frame_mismatch" && said(first.text).contains("no screenshot of this window had been shown") && hint(first.text)?.contains("Aim again") == true && first.text.contains("Screenshot attached, 400x300"), "\(first.text)")
    let blindClicks = await world.calls("click")
    #expect(first.image != nil && blindClicks.isEmpty)
    let second = try await control.executeWithImage(ComputerAction(action: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(said(second.text).hasPrefix("Done: click") && second.image != nil && second.text.contains("The window after the action"))
    let aimed = await world.calls("click")
    #expect(aimed.count == 1 && aimed[0]["capture_id"] == .string("cap1"), "the one it showed is the one it aimed on")

    let textOnly = World(saveButton)
    await textOnly.capturesScreenshots()
    let blind = try await rig(textOnly, seesImages: false).execute(ComputerAction(action: .click, app: "com.t.alpha", x: 1, y: 1))
    #expect(wasRefused(blind) && code(blind) == "no_vision" && hint(blind)?.contains("act on an element_token from get_window_state") == true, "a text-only model is never handed pixels to aim at: \(blind)")
    #expect(await textOnly.calls("click").isEmpty)
}

@Test @MainActor func aPixelStepAfterTheWindowChangedSizeReturnsTheNewScreenshotAndSendsNothing() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    await world.shrinksScreenshotsOnAction()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let moved = try await control.executeWithImage(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .press_key, keys: "tab"), ComputerStep(action: .click, x: 100, y: 50)]))
    let movedClicks = await world.calls("click")
    #expect(outcomes(moved.text) == ["ok", "FAILED"] && moved.text.contains("px_frame_mismatch") && moved.text.contains("now 300x300 px, not the 400x300 px you aimed from") && moved.image != nil && movedClicks.isEmpty, "\(moved.text)")
    let again = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(said(again).hasPrefix("Done: click"), "the batch's own read showed the new size, so the next aim is from it: \(again)")
}

@Test @MainActor func aCoordinatePairInTheTargetIsRefusedEvenAlongsideXAndYAndTheFieldsAloneAreAPixelClick() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    for action in [ComputerAction(action: .click, app: "com.t.alpha", element_token: "60,480", x: 60, y: 480), ComputerAction(action: .click, app: "com.t.alpha", element_token: "x=60 y=480")] {
        let reply = try await control.execute(action)
        #expect(wasRefused(reply) && code(reply) == "invalid_element_token", "\(reply)")
    }
    #expect(await world.calls("click").isEmpty, "a refused target sent nothing")
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 60, y: 480))
    let sent = await world.calls("click")
    #expect(said(reply).hasPrefix("Done: click") && sent.count == 1 && sent[0]["x"] == .number(60) && sent[0]["y"] == .number(480), "\(reply)")
}
#if false

@Test func aWeakRoleIsDoubtedOnlyWhenTheDriverDidNotConfirm() {
    func report(_ effect: String) -> ActionReport { ActionReport(result(["effect": .string(effect), "route": .string("cgevent")])) }
    var changed = report("changed")
    #expect(changed.doubt(role: "AXStaticText") != nil && changed.effect == "unconfirmed" && changed.verified == "unknown")
    var confirmed = report("confirmed")
    #expect(confirmed.doubt(role: "AXGroup") == nil && confirmed.effect == "confirmed")
    var button = report("changed")
    #expect(button.doubt(role: "AXButton") == nil && button.effect == "changed")
}
#endif

@Test @MainActor func severalWindowsDefaultToTheFrontmostAndTheOthersAreListed() async throws {
    let world = World(saveButton)
    await world.opensSecondWindowOnAction()
    let control = rig(world)
    let first = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: first)))
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!wasRefused(look) && look.contains("Used window 12 \"Save\" of 2 windows. Others: 11 \"Doc\" on screen. Pass window to use another."), "\(look)")
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(12))
    let pinned = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 11))
    #expect(!pinned.contains("Used window"))
}

@Test @MainActor func aFloatingPanelIsListedMarkedAndCanBeLookedAtButIsNeverTheDefaultWindow() async throws {
    let world = World(saveButton)
    await world.showsFloatingPanel()
    let control = rig(world)
    let list = try await control.execute(ComputerAction(action: .windows, app: "com.t.alpha"))
    #expect(list.contains("13 | Fonts | 0,0 800x600 | floating panel") && list.contains("11 | Doc") && !list.contains("Tip"), "\(list)")
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(11))
    #expect(look.contains("Open floating panels: 13 \"Fonts\"") && !look.contains("Tip"), "\(look)")
    let inside = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 13))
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

@Test @MainActor func typingAtACanvasGoesOutThroughTheRealKeyboardAndIsNeverProven() async throws {
    let world = World(saveButton)
    let control = rig(world, facts: FieldFacts())
    let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "12+30"))
    let sent = await world.calls("type_text")
    #expect(said(typed).hasPrefix("Done: type") && effect(typed) == "unverifiable" && hint(typed)?.contains("zoom or get_window_state perceive true") == true, "\(typed)")
    #expect(sent.count == 1 && sent[0]["delivery_mode"] == nil && sent[0]["element_token"] == nil)

    let long = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", text: String(repeating: "1", count: 40)))
    #expect(said(long).hasPrefix("Done: type") && effect(long) == "unverifiable", "a canvas takes a long text like a real keyboard: \(long)")
    let secure = try await rig(world, facts: FieldFacts(secure: true)).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "12"))
    #expect(secure.contains("the field is secure"))
    #expect(await world.calls("type_text").count == 2)
}

@Test @MainActor func aDriverRefusalOfKeysAtTheFocusAndOfAClickNeverNameADeliveryMode() async throws {
    let world = World(saveButton)
    await world.setOverride { tool, _ in ["press_key", "click"].contains(tool) ? World.refusal(tool == "click" ? "background_unavailable" : "target_focus_unconfirmed") : nil }
    let control = rig(world)
    let keys = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(code(keys) == "target_focus_unconfirmed" && !keys.contains("delivery_mode") && !keys.contains("foreground"), "\(keys)")
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    #expect(ActionVerdict.parse(click)?["next_call"]?["action"]?.string == "get_window_state" && !click.contains("delivery_mode") && !click.contains("foreground"), "\(click)")
}

@Test @MainActor func aTypeWithNewlinesAndTabsIsOneActionWhoseTextGoesToTheDriverWholeSoItsKeysStayInOrder() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: "5\t7\r\n=A1+A2\n"))
    #expect(!wasRefused(reply) && stepLines(reply).isEmpty, "\(reply)")
    let typed = await world.calls("type_text"), keys = await world.calls("press_key")
    #expect(typed.map { $0["text"]?.string } == ["5\t7\r\n=A1+A2\n"] && keys.isEmpty, "\(typed) \(keys)")
    #expect(typed[0]["element_token"] != nil)
}

@Test @MainActor func aLongTableIsOneTypeAndOneCallAgainstTheBudgetWhateverTheNumberOfCells() async throws {
    let world = World(saveButton)
    let control = rig(world, budget: ComputerBudget(calls: 3))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let table = (1...40).map { row in "Item \(row)\t\(row * 3)\t\(row * 7)" }.joined(separator: "\n")
    let reply = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: table))
    #expect(!wasRefused(reply), "\(reply)")
    let typed = await world.calls("type_text")
    #expect(typed.count == 1 && typed[0]["text"]?.string == table)
    for _ in 0..<2 {
        let next = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
        #expect(!wasRefused(next), "the read is free and the table was one call, so two more are allowed: \(next)")
    }
    let spent = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
    #expect(wasRefused(spent) && spent.contains("report progress"), "\(spent)")
}

@Test @MainActor func aTypeStillRefusesControlCharactersOtherThanReturnAndTab() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    for text in ["a\u{1B}b", "a\u{0}b", "a\u{2028}b"] {
        let reply = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: text))
        #expect(wasRefused(reply) && said(reply).contains("control characters"), "\(reply)")
    }
    #expect(await world.calls("type_text").isEmpty)
}

@Test @MainActor func aBatchCountsAsOneCallAgainstTheBudgetNotOnePerStep() async throws {
    let world = World(saveButton)
    let control = rig(world, budget: ComputerBudget(calls: 3))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let steps = [ComputerStep(action: .click, element_token: "s00000001:0"), ComputerStep(action: .type, element_token: "s00000001:1", text: "a\tb\n"), ComputerStep(action: .press_key, keys: "tab"),
                 ComputerStep(action: .press_key, keys: "tab"), ComputerStep(action: .press_key, keys: "tab")]
    let reply = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: steps))
    #expect(outcomes(reply) == Array(repeating: "ok", count: 5), "\(reply)")
    for _ in 0..<2 {
        let after = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
        #expect(!wasRefused(after), "the read is free, so the batch and two keys are the three calls: \(after)")
    }
    let spent = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
    #expect(wasRefused(spent) && spent.contains("report progress"), "\(spent)")
    let none = try await rig(world, budget: ComputerBudget(calls: 0)).execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .press_key, keys: "tab")]))
    #expect(wasRefused(none) && none.contains("report progress"), "a batch with no budget left is refused: \(none)")
}

@Test @MainActor func aTrailingBackslashNInASingleLineFieldPressesReturnButAKeptOneInATextAreaIsTypedLiterally() async throws {
    let literal = "example.com\\n"
    let bar = World(saveButton)
    let line = rig(bar, facts: FieldFacts(textual: true, singleLine: true))
    _ = try await line.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await line.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: literal))
    #expect(!wasRefused(reply) && said(reply).contains("pressed as Return"), "\(reply)")
    let typed = await bar.calls("type_text").map { $0["text"]?.string }, keys = await bar.calls("press_key").map { $0["key"]?.string }
    #expect(typed == ["example.com"] && keys == ["return"], "\(typed) \(keys)")

    let area = World(saveButton)
    let multi = rig(area, facts: FieldFacts(textual: true))
    _ = try await multi.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await multi.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: literal))
    let kept = await area.calls("type_text").map { $0["text"]?.string }, pressed = await area.calls("press_key")
    #expect(kept == [literal] && pressed.isEmpty, "a text area keeps the two characters: \(kept)")
}

@Test @MainActor func theToolTextTeachesBatchingOnlyWhatIsPredictableOneTypePerStringAndLaunchingANotRunningApp() {
    let text = ComputerTool(control: { throw CancellationError() }).description
    for line in ["Batch only a predictable sequence on the screen you just read", "type takes the whole string in one call", "a real newline in multi-line text presses Return", "Fill a form one field at a time, each by its element_token", "never retype the whole string",
                 "Focus each field by its element_token", "not by Tab chains through a form you have not seen", "launch opens an app, running or not; never report \"not running\" as an answer"] {
        #expect(text.contains(line), "\(line)")
    }
    #expect(!text.contains("\u{2014}") && !text.contains("a real tab") && !text.contains("so a form is one type"))
}

@Test @MainActor func keysToACanvasThatShowsNoFocusAreSentAndNeverProvenExceptToAPageThatHidesItsFields() async throws {
    let world = World(saveButton)
    let page = rig(world, probe: { _, _ in nil }, chromium: { _ in true })
    let refused = try await page.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "tab"))
    #expect(wasRefused(refused) && refused.contains("could not check the field"), "\(refused)")
    let blind = rig(world, probe: { _, _ in nil })
    let tab = try await blind.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "tab"))
    #expect(said(tab).hasPrefix("Done: press") && effect(tab) == "unverifiable", "\(tab)")
    let sent = try await blind.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "cmd+b"))
    #expect(said(sent).hasPrefix("Done: press") && effect(sent) == "unverifiable" && hint(sent)?.contains("zoom or get_window_state perceive true") == true, "\(sent)")
    let typed = try await blind.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hello"))
    #expect(said(typed).hasPrefix("Done: type") && effect(typed) == "unverifiable", "\(typed)")
    let secure = try await rig(world, facts: FieldFacts(secure: true)).execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "a"))
    #expect(wasRefused(secure))
}

@Test @MainActor func returnInABrowserIsConfirmedByTheWindowTitleChangingAndOtherwiseUnverifiable() async throws {
    let delivered: @Sendable (String, [String: JSONValue]) -> JSONValue? = { tool, _ in
        tool == "press_key" ? .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("cgevent"), "delivery": .object(["mode": .string("background")])]), "content": .array([])]) : nil
    }
    let world = World(saveButton)
    await world.setOverride(delivered)
    await world.retitlesOnAction("Example Domain")
    let went = try await rig(world, chromium: { _ in true }).execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(effect(went) == "confirmed" && ActionVerdict.parse(went)?["verified"] == .bool(true), "\(went)")

    let still = World(saveButton)
    await still.setOverride(delivered)
    let stuck = try await rig(still, chromium: { _ in true }).execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(effect(stuck) == "unverifiable" && hint(stuck)?.contains("page did not change") == true, "\(stuck)")
    let native = try await rig(still).execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(effect(native) == "unverifiable" && hint(native)?.contains("address bar") != true, "a native app is not given a navigation verdict: \(native)")
}

@Test @MainActor func aLaunchBringsTheAppForwardAndRestoresItsWindow() async throws {
    let gamma = RunningApp(name: "Gamma", bundleID: "com.t.gamma", pid: 301)
    let world = World(saveButton)
    await world.minimizeWindow()
    let forwarded = Tally()
    let control = rig(world, comeForward: { pid, window in forwarded.add(Int(pid) * 1000 + window); await world.showWindow(); return true }, extra: [gamma])
    let front = try await control.execute(ComputerAction(action: .launch, app: "com.t.gamma"))
    #expect(said(front).contains("brought it forward") && ActionVerdict.parse(front)?["delivery"] == nil && forwarded.values == [301_011], "\(front)")
}

@Test @MainActor func aPixelActIsRefusedWhenTheWindowChangedSizeSinceTheLookItAimedFrom() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots()
    let control = rig(world, seesImages: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    await world.resizeWindow(to: 900)
    let refused = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 100, y: 50))
    #expect(wasRefused(refused) && code(refused) == "px_frame_mismatch" && said(refused).contains("moved or was resized") && hint(refused)?.contains("get_window_state, then use the coordinates of its screenshot") == true, "\(refused)")
    #expect(await world.calls("click").isEmpty)
}

@Test @MainActor func everyScrollInARowIsSentAndNoneIsNaggedAboutLookingForTheItem() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    var replies: [String] = []
    var current = look
    for _ in 0..<4 {
        replies.append(try await control.execute(ComputerAction(action: .scroll, app: "com.t.alpha", element_token: token("Save", in: current), text: "down")))
        current = try await relook(control)
    }
    #expect(replies.map(effect) == Array(repeating: "confirmed", count: 4) && replies.allSatisfy { hint($0) == nil }, "\(replies)")
    #expect(await world.calls("scroll").count == 4)
}

private let longList = (0..<30).map { World.Node(role: "AXStaticText", label: "Row \($0)") }

@Test @MainActor func aScrollAtAnElementOutsideTheWindowAsksTheDriverToRevealIt() async throws {
    let world = World(longList)
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .scroll, app: "com.t.alpha", element_token: token("Row 25", in: look), text: "down"))
    let again = try await relook(control)
    _ = try await control.execute(ComputerAction(action: .scroll, app: "com.t.alpha", element_token: token("Row 2", in: again), text: "down"))
    let calls = await world.calls("scroll")
    #expect(calls.count == 2 && calls[0]["reveal"] == .bool(true) && calls[1]["reveal"] == nil, "\(calls)")
}

@Test @MainActor func aWindowIdThatIsNotOpenIsRefusedButAnImplicitTargetThatWasReplacedFallsToTheSameAppsFrontWindowAndSaysSo() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let first = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 99))
    #expect(wasRefused(first) && code(first) == "window_not_found" && said(first).contains("Window 99 is not an open window of Alpha"), "\(first)")
    #expect(ActionVerdict.parse(first)?["next_call"]?["action"] == .string("windows"), "\(first)")
    let acted = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", window: 99, keys: "tab"))
    let pressed = await world.calls("press_key")
    #expect(wasRefused(acted) && code(acted) == "window_not_found" && pressed.isEmpty, "\(acted)")
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    await world.renumberMainWindow(to: 21)
    let implicit = try await control.execute(ComputerAction(action: .hotkey, keys: "tab"))
    #expect(said(implicit).hasPrefix("Done") && implicit.contains("Window 11 is not open any more, so window 21"), "\(implicit)")
    #expect(await world.calls("press_key").first?["window_id"] == .number(21))
}

@Test @MainActor func aWindowIdIsNeverSwappedForAnotherWindowOfTheLastTargetsApp() async throws {
    let world = World(saveButton)
    let control = rig(world, windowOwner: { $0 == 45994 ? 999 : $0 == 12 ? 102 : nil })
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let foreign = try await control.execute(ComputerAction(action: .window, window: 45994, text: "frame", x: 5, y: 5, width: 300, height: 200))
    #expect(wasRefused(foreign) && code(foreign) == "window_not_found" && said(foreign).contains("Window 45994 is not an open window of Alpha"), "the id's owner is not running, so the last target is asked and has no such window: \(foreign)")
    let other = try await control.execute(ComputerAction(action: .window, window: 12, text: "frame", x: 5, y: 5, width: 300, height: 200))
    #expect(wasRefused(other) && code(other) == "window_not_found" && said(other).contains("of Beta"), "the id belongs to Beta, which does not list it: \(other)")
    #expect(await world.calls("list_windows").last?["pid"] == .number(102), "the app is resolved from the window's owner")
    #expect(await world.calls("set_window").isEmpty, "nothing was moved")
}

@Test @MainActor func aWindowIdWithNoAppIsResolvedFromItsOwnerAndOnlyRefusedWhenNoOwnerIsFound() async throws {
    let world = World(saveButton)
    let owned = try await rig(world, windowOwner: { $0 == 11 ? 101 : nil }).execute(ComputerAction(action: .windows, window: 11))
    #expect(!wasRefused(owned) && owned.contains("11 | Doc"), "\(owned)")
    let moved = try await rig(world, windowOwner: { $0 == 11 ? 101 : nil }).execute(ComputerAction(action: .window, window: 11, text: "frame", x: 5, y: 5, width: 300, height: 200))
    let placed = await world.calls("set_window").last
    #expect(!wasRefused(moved) && placed?["pid"] == .number(101), "\(moved)")
    let unowned = try await rig(world).execute(ComputerAction(action: .windows, window: 11))
    #expect(wasRefused(unowned) && said(unowned).contains("Name an app"), "\(unowned)")
}

@Test @MainActor func aWindowIdFromAnotherAppIsRefusedForInputToo() async throws {
    let world = World(saveButton)
    let control = rig(world, windowOwner: { $0 == 11 ? 102 : nil })
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .hotkey, window: 11, keys: "tab"))
    let pressed = await world.calls("press_key")
    #expect(wasRefused(reply) && code(reply) == "target_mismatch" && pressed.isEmpty, "input never lands in an app the model has not read: \(reply)")
}

@Test @MainActor func aWindowThatCameBackUnderANewIdIsFoundByItsTitleOnlyForTheImplicitTarget() async throws {
    let world = World(saveButton)
    await world.opensSecondWindowOnAction()
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 11))
    _ = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", window: 11, keys: "tab"))
    await world.renumberMainWindow(to: 21)
    let explicit = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 11))
    #expect(wasRefused(explicit) && code(explicit) == "window_not_found", "\(explicit)")
    _ = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "tab"))
    #expect(await world.calls("press_key").last?["window_id"] == .number(21), "the front is the Save sheet, 12, but the same title is window 21")
}

@Test @MainActor func aWindowThatIsNotOnScreenIsStillRefusedWhereItCannotBeBroughtForward() async throws {
    let world = World(saveButton)
    await world.hideWindow()
    let control = rig(world, realPointer: false)
    let hidden = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", window: 11))
    #expect(wasRefused(hidden) && hidden.contains("is on another Space") && code(hidden) == "other_space", "\(hidden)")
}

private func code(_ reply: String) -> String? { ActionVerdict.parse(reply)?["error_code"]?.string }

private let menuBar = [World.Node(role: "AXMenuBarItem", label: "File"), World.Node(role: "AXMenuBarItem", label: "Edit")]

@Test @MainActor func anAppWithNoWindowIsReadAsItsMenuBarWithTokens() async throws {
    let world = World(menuBar)
    await world.closeEveryWindow()
    let look = try await rig(world).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!wasRefused(look) && look.contains("no window (windows: 0)") && look.contains("File > New with menu"), "\(look)")
    let rows = look.split(separator: "\n").filter { $0.hasPrefix("s0") && $0.contains("|") }
    #expect(rows.count == 2 && rows[0].contains("File") && rows[1].contains("Edit"), "menu bar items get tokens: \(look)")
    let reads = await world.calls("get_window_state")
    #expect(reads.count == 1 && reads[0]["window_id"] == .number(0) && reads[0]["include_screenshot"] == .bool(false))
    #expect(try await rig(world).execute(ComputerAction(action: .windows, app: "com.t.alpha")).contains("has no open window. Choose a menu item"))
}

@Test @MainActor func aMenuIsChosenInAnAppWithNoWindowWithoutAWindowId() async throws {
    let world = World(menuBar)
    await world.closeEveryWindow()
    let control = rig(world)
    let done = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New"))
    #expect(said(done) == "Done: menu File > New" && effect(done) == "confirmed", "\(done)")
    let calls = await world.calls("invoke_menu")
    #expect(calls.count == 1 && calls[0]["window_id"] == nil && calls[0]["pid"] == .number(101) && calls[0]["path"] == .array([.string("File"), .string("New")]))
    #expect(done.contains("The window after the action") && done.contains("menu bar"), "the app has no window, so its menu bar is what is read after: \(done)")
}

@Test @MainActor func anActThatNeedsAWindowIsRefusedAsNoWindowAndPointsAtTheMenu() async throws {
    let world = World(menuBar)
    await world.closeEveryWindow()
    let refused = try await rig(world).execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "cmd+n"))
    #expect(wasRefused(refused) && code(refused) == "no_window" && hint(refused)?.contains("menu") == true, "\(refused)")
    #expect(await world.calls("hotkey").isEmpty)
}

@Test @MainActor func aMinimizedWindowIsSaidSoAndStillTakesAMenu() async throws {
    let world = World(saveButton)
    await world.minimizeWindow()
    let control = rig(world, realPointer: false)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(wasRefused(look) && code(look) == "minimized" && look.contains("is minimized") && !look.contains("another Space"), "\(look)")
    let menu = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New"))
    let invoked = await world.calls("invoke_menu").first
    #expect(!wasRefused(menu) && invoked?["window_id"] == .number(11), "\(menu)")
}

@Test @MainActor func aLaunchThatShowsNoWindowSucceedsWithWindowsZeroAndAHint() async throws {
    let reply = try await rig(World(menuBar)).execute(ComputerAction(action: .launch, app: "com.t.gamma"))
    let parsed = ActionVerdict.parse(reply)
    #expect(parsed?["effect"] == .string("confirmed") && parsed?["windows"] == .number(0) && hint(reply)?.contains("File > New") == true, "\(reply)")
}

@Test @MainActor func aLoneMenuTitleReturnsItsItemsWithoutReadingTheWindowAgain() async throws {
    let world = World(menuNodes)
    await world.setOverride { tool, _ in
        tool == "invoke_menu" ? .object(["structuredContent": .object(["menu_items": .array([.string("Undo"), .string("Select All")]), "menu": .string("Edit")]), "content": .array([])]) : nil
    }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let listed = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "Edit"))
    #expect(wasRefused(listed) && code(listed) == "menu_not_chosen" && said(listed).hasPrefix("NOT performed: Menu Edit holds: Undo, Select All. Nothing was pressed") && hint(listed)?.contains("menu with text \"Edit > <item>\"") == true, "\(listed)")
    #expect(await world.tools == ["list_windows", "get_window_state", "get_window_state", "list_windows", "invoke_menu"], "a tree with no text rows is photographed once, and no window is read after the listing")
}

private let formatted = [World.Node(role: "AXTextArea", label: "Rick test line", format: "selection chars 0-14: regular, Helvetica 12pt")]

@Test @MainActor func aLookShowsTheFormatOfATextAreaAfterItsRow() async throws {
    let world = World(formatted)
    let look = try await rig(world).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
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
    let bold = try await control.check(app: "com.t.alpha", label: "", text: "bold")
    #expect(bold.verified == "true", "\(bold)")
    let sent = try #require(await world.calls("verify_state").first)
    let element = try #require(sent["expect"]?.array?.first?["element"])
    #expect(element["selector"]?["role"] == .string("AXTextArea") && element["bold"] == .bool(true) && element["italic"] == nil && element["value_equals"] == nil)

    await world.setOverride { tool, _ in tool == "verify_state" ? verifyOutcome("unsatisfied") : nil }
    let wrong = try await control.check(app: "com.t.alpha", label: "Rick test line", text: "bold")
    #expect(wrong.verified == "false" && wrong.text.contains("does not have that format"), "\(wrong)")
    #expect(try #require(await world.calls("verify_state").last?["expect"]?.array?.first?["element"]?["selector"])["label_contains"] == .string("Rick test line"))

    await world.setOverride { tool, _ in tool == "verify_state" ? verifyOutcome("unknown") : nil }
    let unknown = try await control.check(app: "com.t.alpha", label: "", text: "not italic")
    #expect(unknown.verified == "unknown" && unknown.text.contains("the format is unverified") && unknown.text.contains("never claim it from how the text looks"), "\(unknown)")
}

@Test @MainActor func anOrdinaryVerifyTextIsStillAValueCheck() async throws {
    let world = World(formatted)
    let control = rig(world)
    _ = try await control.check(app: "com.t.alpha", label: "Name", text: "Rick")
    let element = try #require(await world.calls("verify_state").first?["expect"]?.array?.first?["element"])
    #expect(element["value_equals"] == .string("Rick") && element["bold"] == nil)
}

@Test @MainActor func everyRefusalEndsWithAConcreteNext() async throws {
    let codes = ["point_outside_window", "target_occluded", "background_unavailable", "px_capture_unavailable", "px_frame_mismatch", "stale_element",
                 "element_not_visible", "menu_path_unavailable", "set_value_unavailable", "lane_busy", "permission_required", "invalid_argument", "window_target_not_found", "target_focus_unconfirmed"]
    for code in codes {
        let line = ActionReport(result(["code": .string(code), "effect": .string("refused"), "hint": .string("no")], error: true)).sentence("click")
        #expect(line.hasSuffix(".") && line.contains("Next: ") && !line.hasSuffix("Next: ask the user."), "\(code): \(line)")
    }

    let world = World(saveButton)
    let key = try await rig(world).execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "hyper+z"))
    #expect(wasRefused(key) && hint(key)?.contains("Next: use type for literal text, or press_key or hotkey with a key or chord such as cmd+l") == true, "\(key)")
    let keysSent = await world.calls("press_key").count + world.calls("hotkey").count
    #expect(keysSent == 0)

    let broke = rig(world, budget: ComputerBudget(calls: 0))
    let spent = try await broke.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))
    #expect(wasRefused(spent) && spent.contains("Next: report progress to the user and stop"), "\(spent)")
}

@Test @MainActor func aLinkInMailIsNeverClickedAndTheModelIsToShowTheAddress() async throws {
    let mail = RunningApp(name: "Mail", bundleID: "com.apple.mail", pid: 103)
    let world = World([World.Node(role: "AXLink", label: "Reset your password"), World.Node(role: "AXButton", label: "Archive")])
    let control = rig(world, extra: [mail])
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.apple.mail"))
    let link = try await control.execute(ComputerAction(action: .click, app: "com.apple.mail", element_token: token("Reset your password", in: look)))
    #expect(wasRefused(link) && said(link).contains("does not click links in Mail") && hint(link)?.contains("Next: read the full URL") == true && hint(link)?.contains("browse open or apps openURL") == true, "\(link)")
    #expect(await world.calls("click").isEmpty)
    let button = try await control.execute(ComputerAction(action: .click, app: "com.apple.mail", element_token: token("Archive", in: look)))
    #expect(said(button).hasPrefix("Done: click"), "\(button)")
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

// MARK: Route rule: one input path, the real pointer and keyboard

private func accessibilityReply(_ effect: String = "unverifiable") -> JSONValue {
    .object(["structuredContent": .object(["effect": .string(effect), "route": .string("accessibility")]), "content": .array([])])
}

/// What the driver says to every act.
private func answering(_ reply: JSONValue) -> @Sendable (String, [String: JSONValue]) -> JSONValue? {
    { name, _ in ["click", "type_text", "press_key", "hotkey", "scroll", "drag", "set_value"].contains(name) ? reply : nil }
}

@Test @MainActor func aWindowAwayFromThisSpaceIsOnlyBroughtForwardOnceTheSensitiveAppIsAllowed() async throws {
    let world = World(saveButton)
    await world.hideWindow()
    let forwarded = Tally()
    let prompts = ConsentLog()
    prompts.allowReal = false
    let control = rig(world, prompts: prompts, sensitive: true, comeForward: { pid, _ in forwarded.add(Int(pid)); await world.showWindow(); return true })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(wasRefused(look) && forwarded.values.isEmpty && prompts.real.count == 1, "a declined takeover does not bring it: \(look)")
    prompts.allowReal = true
    let again = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "a"))
    #expect(said(again).hasPrefix("Done: press") && forwarded.values == [101], "\(again)")
}

@Test @MainActor func afterAFailedActTheWindowIsReadAndNothingIsSentToAWindowThatWasNeverRead() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(menuFailure("Clicking \"Save\" failed with accessibility error -25204. It may have partly run.")))
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let failed = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    let clicks = await world.calls("click").count
    #expect(said(failed).hasPrefix("Failed: click") && effect(failed) == "unverifiable" && code(failed) == "outcome_unknown" && clicks == 1, "\(failed)")
    #expect(failed.contains("The window after the action"), "the failed act ends with the window read, which is the read the unknown outcome waited for: \(failed)")
    let again = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: try await relook(control))))
    let resent = await world.calls("click").count
    #expect(said(again).hasPrefix("Failed: click") && resent == 2, "the window was read since, so the click is sent: \(again)")

    let unread = World(saveButton)
    await unread.setOverride(answering(accessibilityReply()))
    await unread.setDiff("")
    let blind = rig(unread, realPointer: true)
    let noLook = try await blind.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 3, y: 4))
    let sent = await unread.calls("click")
    #expect(wasRefused(noLook) && sent.isEmpty)
}

@Test @MainActor func textForATerminalIsTypedByKeysAndAnythingElseMayBePasted() async throws {
    let terminal = World(saveButton)
    _ = try await rig(terminal, facts: FieldFacts(textual: true, terminal: true)).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "ls"))
    #expect(await terminal.calls("type_text").first?["keys_only"] == .bool(true))
    let plain = World(saveButton)
    _ = try await rig(plain).execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hello"))
    #expect(await plain.calls("type_text").first?["keys_only"] == nil)
}

@Test func theSchemaAndTheGuideOfferTheModelNoDeliveryMode() throws {
    let tool = ComputerTool(control: { throw CancellationError() })
    let schema = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(tool.parameters)) as? [String: Any])
    let fields = try #require(schema["properties"] as? [String: Any])
    #expect(fields["delivery_mode"] == nil && fields["foreground"] == nil && fields["steps"] != nil)
    let steps = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ComputerStep.generationSchema)) as? [String: Any])
    #expect((steps["properties"] as? [String: Any])?["delivery_mode"] == nil)
    for word in ["delivery_mode", "rung", "pointer (last resort"] { #expect(!tool.description.contains(word), "\(word)") }
    #expect(tool.description.contains("Rick picks how input goes in"))
}

@Test @MainActor func quotesInTypedTextAndTargetsNeverEndTheQuotedPartOfAnIntent() {
    let typed = AppControl.intent(.type, ComputerAction(action: .type, app: "Notes", element_token: "Say \"in\"", text: "pay \"in\" cash"))
    #expect(typed.filter { $0 == "\"" }.count == 4, "\(typed)")
    #expect(typed == "type \"pay 'in' cash\" into \"Say 'in'\" in Notes")
    #expect(AppControl.intent(.set_value, ComputerAction(action: .set_value, app: "Notes", element_token: "Volume", text: "a\" in \"b")) == "set \"Volume\" to \"a' in 'b\" in Notes")
}

@Test @MainActor func aTokenTargetIsNamedByItsRowInTheLatestSnapshotAndOtherwiseByTheToken() async throws {
    let click = ComputerAction(action: .click, app: "Chrome", element_token: "s0000000f:19")
    #expect(AppControl.intent(.click, click, label: "Learn \"more\"") == "click \"Learn 'more'\" in Chrome")
    #expect(AppControl.intent(.click, click, label: "") == "click element s0000000f:19 in Chrome")
    #expect(AppControl.intent(.click, click) == "click element s0000000f:19 in Chrome")
    #expect(AppControl.intent(.click, ComputerAction(action: .click, app: "Chrome", element_token: "Save"), label: "Other") == "click \"Save\" in Chrome")

    let steps = OSAllocatedUnfairLock(initialState: [String]())
    let trace = ToolTrace()
    _ = trace.subscribe { event in if case .started(_, "act", let argument) = event { steps.withLock { $0.append(argument) } } }
    let control = AppControl(client: World(saveButton), consent: consent(ConsentLog()), budget: ComputerBudget(), trace: trace, locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) })
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    #expect(steps.withLock { $0 } == ["click element s00000001:0 in com.t.alpha", "click \"Save\" in com.t.alpha"])
}

@Test @MainActor func anActAfterTheTurnEndedDoesNotBringTheOverlayBack() async throws {
    let status = ComputerUseStatus()
    let overlay = DesktopOverlay(status: status)
    let box = ControlBox()
    let control = AppControl(client: World(saveButton), consent: consent(ConsentLog()), budget: ComputerBudget(), trace: ToolTrace(), locks: AppLocks(), running: { [alpha] }, probe: { _, _ in FieldFacts(textual: true) },
                             realPointer: { await box.control?.finish(); return false }, overlay: overlay)
    box.control = control
    _ = try? await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "Save"))
    #expect(status.app == nil)
}

@MainActor private final class ControlBox { var control: AppControl? }

@Test func theComputerSchemaTypesEveryRequiredFieldAsAScalarOrListTheTurnLoopCanFillWhenOmitted() throws {
    let schema = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ComputerTool(control: { throw CancellationError() }).parameters)) as? [String: Any])
    let fields = try #require(schema["properties"] as? [String: [String: Any]])
    let required = try #require(schema["required"] as? [String])
    #expect(required.contains("action") && !required.contains("steps"))
    for name in required { #expect(["string", "integer", "number", "boolean", "array"].contains(fields[name]?["type"] as? String ?? ""), "\(name)") }
}

@Test func everyEffectReadsAsOneOfFiveVerdicts() {
    func label(_ effect: String) -> String {
        ActionReport(.object(["structuredContent": .object(["effect": .string(effect)])])).verdictEffect
    }
    #expect(label("confirmed") == "confirmed" && label("partial") == "partial" && label("suspected_noop") == "suspected_noop")
    #expect(label("changed") == "unverifiable" && label("unconfirmed") == "unverifiable" && label("") == "unverifiable")
    #expect(label("refused") == "refused")
}

@Test @MainActor func theAppListNamesAMenuBarAppsKind() async throws {
    let bar = RunningApp(name: "Bar", bundleID: "com.t.bar", pid: 110, kind: "menubar")
    let list = try await rig(World(saveButton), extra: [bar]).execute(ComputerAction(action: .apps))
    #expect(list.contains("Bar | com.t.bar | pid 110 | menubar") && !list.contains("Alpha | com.t.alpha | pid 101 |  "), "\(list)")
}

@Test @MainActor func anActWaitsOneSecondAndLongerWhileTheWindowShowsABusyIndicator() async throws {
    let world = World(saveButton)
    let polls = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(world, pulse: { _ in (busy: polls.withLock { $0 += 1; return $0 } < 45, hash: 1) })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let start = ContinuousClock.now
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(ContinuousClock.now - start >= .milliseconds(1400))
    #expect(ContinuousClock.now - start < .seconds(5.5))
}

@Test @MainActor func anActSettlesAsSoonAsTheTreeReadsTheSameTwice() async throws {
    let polls = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(World(saveButton), pulse: { _ in polls.withLock { $0 += 1 }; return (busy: false, hash: 1) })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(polls.withLock { $0 } == 3, "one poll to start and two equal ones: no fixed floor")
}

@Test @MainActor func aTreeThatKeepsChangingIsWaitedForOnlyUpToTheSettleCap() async throws {
    let ticks = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(World(saveButton), pulse: { _ in (busy: false, hash: ticks.withLock { $0 += 1; return $0 }) })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let start = ContinuousClock.now
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    let took = ContinuousClock.now - start
    #expect(took >= .milliseconds(400) && took < .milliseconds(1500), "bounded, not waiting for a tree that never rests: \(took)")
}

@Test func anElementTakesTypedTextWhenItsRoleOrItsAttributesSayItDoes() {
    #expect(FieldClaim(role: "AXCell").verdict == .text, "a spreadsheet cell")
    #expect(FieldClaim(role: "AXSearchField").verdict == .text && FieldClaim(role: "AXTextField").verdict == .text)
    #expect(FieldClaim(role: "AXGroup", editable: true).verdict == .text, "a rich editor inside a page")
    #expect(FieldClaim(role: "AXStaticText", settableSelection: true).verdict == .text)
    #expect(FieldClaim(role: "AXGroup", settableValue: true).verdict == .text)
    #expect(FieldClaim(role: "AXSlider", settableValue: true).verdict == .none && FieldClaim(role: "AXCheckBox", settableValue: true).verdict == .none, "a settable value that is not text")
    #expect(FieldClaim(role: "AXButton").verdict == .none)
    #expect(FieldClaim(role: "AXUnknown", caret: true).verdict == .unproven, "typed into on the caret, never proven")
}

@Test @MainActor func aChromiumPageThatShowsNoFieldIsTypedIntoAfterAClickAndASecureOneStaysRefused() async throws {
    let world = World(saveButton)
    await world.capturesScreenshots(); await world.setOverride(cgeventReply)
    let page = rig(world, probe: { _, _ in FieldFacts() }, seesImages: true, chromium: { $0 == 101 })
    _ = try await page.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await page.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 110, y: 100))
    let typed = try await page.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hello rick"))
    #expect(said(typed).hasPrefix("Done: type"), "\(typed)")

    let secure = rig(world, probe: { _, _ in FieldFacts(secure: true) }, seesImages: true, chromium: { $0 == 101 })
    _ = try await secure.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await secure.execute(ComputerAction(action: .click, app: "com.t.alpha", x: 110, y: 100))
    #expect(wasRefused(try await secure.execute(ComputerAction(action: .type, app: "com.t.alpha", text: "hello rick"))))
}

@Test @MainActor func aLookThatFindsNoRowsSaysNothingWasReadAndAsksTheChromiumPageAgain() async throws {
    let world = World([])
    let woken = OSAllocatedUnfairLock(initialState: 0)
    let control = rig(world, chromium: { _ in true }, wake: { _ in woken.withLock { $0 += 1 }; return false })
    let text = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(text.contains("No content was read") && text.contains("Do not describe"), "\(text)")
    #expect(woken.withLock { $0 } >= 2, "the empty read woke the page again")
    let screenshots = await world.calls("get_window_state").compactMap { $0["include_screenshot"] }
    #expect(screenshots.last == .bool(true))
}

// MARK: Delivery rungs

private func clickReply(_ data: [String: JSONValue], error: Bool = false) -> JSONValue {
    .object(["isError": .bool(error), "structuredContent": .object(data), "content": .array([])])
}

@Test func aStepCarriesNoDeliveryModeIntoItsAction() {
    let step = ComputerStep(action: .click, element_token: "s00000001:0")
    let act = step.asAction(in: ComputerAction(action: .wait, app: "com.t.alpha", steps: [step]))
    #expect(ActionVerdict.call(act)["delivery_mode"] == nil)
}

@Test func aReportNamesHowTheInputReallyTravelled() {
    func route(_ route: String, _ eventRoute: String?, _ delivery: String) -> String {
        var data: [String: JSONValue] = ["effect": .string("unverifiable"), "route": .string(route), "delivery": .object(["mode": .string(delivery)])]
        if let eventRoute { data["event_route"] = .string(eventRoute) }
        return ActionReport(result(data)).routeName
    }
    #expect(route("accessibility", nil, "background") == "ax" && route("ax_menu_item", nil, "background") == "ax")
    #expect(route("key_events", "hid_tap", "foreground") == "global_input" && route("cgevent", "hid_tap", "pointer") == "global_input")
    #expect(route("cgevent", "hardware_pointer", "pointer") == "hardware_pointer")
}

@Test @MainActor func aBatchStepGoesOutAsTheUsersOwnPointerAndTheBatchSaysNothingOfADeliveryMode() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .click, element_token: "s00000001:0")]))
    #expect(await world.calls("click").first?["delivery_mode"] == nil, "\(reply)")
    #expect(ActionVerdict.parse(reply)?["delivery"] == nil, "\(reply)")
}

@Test @MainActor func anActIsAuditedWithoutADeliveryAndAsksTheDriverForTheRealPointer() async throws {
    let rows = OSAllocatedUnfairLock(initialState: [String]())
    let audit: AppControl.Audit = { _, summary, _ in
        rows.withLock { $0.append(summary) }
        return { _ in }
    }
    let world = World(saveButton)
    let control = rig(world, audit: audit)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    #expect(rows.withLock { $0 }.last?.contains("delivery") == false)
    #expect(await world.calls("click").first?["delivery_mode"] == nil)
}

@Test @MainActor func aGestureNeverWaitsForTheUsersHandsToGoQuiet() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let start = ContinuousClock.now
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    #expect(!wasRefused(reply), "\(reply)")
    #expect(ContinuousClock.now - start < .seconds(2), "no idle wait before acting")
    #expect(await world.calls("click").count == 1)
}

@Test @MainActor func aRefusalNeverOffersADeliveryMode() async throws {
    let world = World(saveButton)
    await world.setOverride { tool, _ in
        tool == "click" ? clickReply(["code": .string("background_unavailable"), "effect": .string("refused"), "reason": .string("window_not_on_screen"), "hint": .string("The window is not on screen.")], error: true) : nil
    }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "s00000001:0"))
    #expect(wasRefused(reply) && ActionVerdict.parse(reply)?["next_call"]?["delivery_mode"] == nil && !reply.contains("delivery_mode"), "\(reply)")
    #expect(await world.calls("click").count == 1, "the call went out once and nothing was offered to repeat it")
}

@Test @MainActor func aClickThatDidNothingPointsToADifferentApproachNeverToADeliveryMode() async throws {
    let world = World(saveButton)
    await world.setOverride { tool, _ in
        tool == "click" ? clickReply(["effect": .string("suspected_noop"), "route": .string("cgevent"), "event_route": .string("hardware_pointer"), "delivery": .object(["mode": .string("pointer")])]) : nil
    }
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    let verdict = try #require(ActionVerdict.parse(reply))
    #expect(verdict["effect"] == .string("suspected_noop") && verdict["route"] == .string("global_input") || verdict["route"] == .string("hardware_pointer"), "\(reply)")
    #expect(verdict["next_call"] == .null && reply.contains("The window after the action"), "the window is attached, so no read is asked for: \(reply)")
    #expect(hint(reply)?.contains("menu path or a keyboard shortcut") == true && !reply.contains("delivery_mode"), "\(reply)")
}

// MARK: window, geometry, hover, drag

private func setWindowReply(_ frame: CGRect, effect: String = "confirmed") -> JSONValue {
    .object(["structuredContent": .object(["effect": .string(effect), "route": .string("accessibility"), "delivery": .object(["mode": .string("background")]), "frame": .rect(frame)]), "content": .array([])])
}

@Test @MainActor func windowCenterPlacesTheWindowInTheVisibleFrameAndReportsWhereItLanded() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "set_window" ? setWindowReply(CGRect(x: 320, y: 163, width: 800, height: 600)) : nil }
    let control = rig(world)
    let reply = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "center"))
    let call = try #require(await world.calls("set_window").last)
    #expect(call["operation"] == .string("frame") && call["x"] == .number(320) && call["y"] == .number(163) && call["width"] == .number(800) && call["height"] == .number(600) && call["window_id"] == .number(11), "\(call)")
    #expect(effect(reply) == "confirmed" && said(reply).contains("window center of Alpha, now 320,163 800x600"), "\(reply)")
}

@Test @MainActor func aMoveIsClampedToTheVisibleFrameAndTheOtherOperationsNeedNoFrame() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "set_window" ? setWindowReply(CGRect(x: 640, y: 300, width: 800, height: 600)) : nil }
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "move", x: 5000, y: 5000))
    let moved = try #require(await world.calls("set_window").last)
    #expect(moved["x"] == .number(640) && moved["y"] == .number(300) && moved["width"] == .number(800), "\(moved)")
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "resize", width: 3000, height: 2000))
    let resized = try #require(await world.calls("set_window").last)
    #expect(resized["x"] == .number(0) && resized["y"] == .number(25) && resized["width"] == .number(1440) && resized["height"] == .number(875), "a window never grows past the usable screen")
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "Minimize"))
    let minimized = try #require(await world.calls("set_window").last)
    #expect(minimized["operation"] == .string("minimize") && minimized["x"] == nil)
}

@Test @MainActor func windowZoomFillsTheUsableAreaOfTheDisplayAsAFrameAndNeverTogglesFullScreen() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "set_window" ? setWindowReply(screen.visible) : nil }
    let control = rig(world)
    let reply = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "zoom"))
    let call = try #require(await world.calls("set_window").last)
    #expect(call["operation"] == .string("frame") && call["x"] == .number(0) && call["y"] == .number(25) && call["width"] == .number(1440) && call["height"] == .number(875), "\(call)")
    #expect(effect(reply) == "confirmed" && said(reply).contains("now 0,25 1440x875"), "\(reply)")
    let text = ComputerTool(control: { throw CancellationError() }).description
    let schema = try #require(String(data: JSONEncoder().encode(ComputerAction.generationSchema), encoding: .utf8))
    #expect(schema.contains("zoom (fill the display's usable area, not full screen)") && text.contains("window moves, resizes or changes a window"))
}

@Test @MainActor func aWindowActionWithoutWhatItNeedsSendsNothingAndSaysWhatToPass() async throws {
    let world = World(saveButton)
    let control = rig(world)
    for (text, needs) in [("move", "x and y"), ("resize", "width and height"), ("frame", "x, y, width and height")] {
        let reply = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: text, x: 5))
        #expect(wasRefused(reply) && ActionVerdict.parse(reply)?["error_code"]?.string == "invalid_argument" && said(reply).contains(needs), "\(text): \(reply)")
    }
    let unknown = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "juggle"))
    #expect(wasRefused(unknown) && said(unknown).contains("full_screen"), "\(unknown)")
    #expect(await world.calls("set_window").isEmpty)
}

@Test @MainActor func anActionMissingItsRequiredFieldsIsRefusedBeforeAnythingIsReadAndNamesTheFieldWithAnExampleCall() async throws {
    let world = World(saveButton)
    let control = rig(world, seesImages: true)
    let cases: [(ComputerAction, field: String, example: [String: JSONValue])] = [
        (ComputerAction(action: .zoom, app: "com.t.alpha"), "x, y, end_x and end_y", ["x": .number(100), "y": .number(100), "end_x": .number(400), "end_y": .number(300)]),
        (ComputerAction(action: .zoom, app: "com.t.alpha", x: 50, y: 50), "end_x and end_y", ["end_x": .number(400)]),
        (ComputerAction(action: .click, app: "com.t.alpha"), "an element_token, or x and y", ["x": .number(120), "y": .number(80)]),
        (ComputerAction(action: .hover, app: "com.t.alpha"), "an element_token, or x and y", ["x": .number(120)]),
        (ComputerAction(action: .drag, app: "com.t.alpha", x: 10, y: 10), "end_x and end_y", ["x": .number(120), "end_x": .number(300), "end_y": .number(80)]),
        (ComputerAction(action: .type, app: "com.t.alpha"), "text", ["text": .string("hello")]),
        (ComputerAction(action: .set_value, app: "com.t.alpha", text: "42"), "element_token", ["element_token": .string("s0000002a:11"), "text": .string("42")]),
        (ComputerAction(action: .press_key, app: "com.t.alpha"), "keys", ["keys": .string("return")]),
        (ComputerAction(action: .hotkey, app: "com.t.alpha"), "keys", ["keys": .string("cmd+l")]),
        (ComputerAction(action: .scroll, app: "com.t.alpha", text: "sideways"), "up, down, left or right", ["text": .string("down")]),
        (ComputerAction(action: .menu, app: "com.t.alpha", text: " > "), "a path such as File > Save", ["text": .string("File > Save")]),
    ]
    for (action, field, example) in cases {
        let reply = try await control.execute(action)
        let call = ActionVerdict.parse(reply)?["next_call"]
        #expect(wasRefused(reply) && code(reply) == "invalid_argument" && said(reply).contains("needs") && said(reply).contains(field), "\(action.action): \(reply)")
        #expect(call?["action"] == .string(action.action.rawValue) && example.allSatisfy { call?[$0.key] == $0.value }, "\(action.action) next_call: \(reply)")
    }
    let sent = await world.tools
    #expect(sent.isEmpty, "no window was listed or read and nothing was sent: \(sent)")
}

@Test @MainActor func anActionThatHasItsRequiredFieldsIsNotTakenForOneThatDoesNot() {
    let have: [ComputerAction] = [ComputerAction(action: .zoom, text: "B3"), ComputerAction(action: .zoom, x: 10, y: 10, end_x: 90, end_y: 90), ComputerAction(action: .click, element_token: "s0000002a:1"),
                                  ComputerAction(action: .click, x: 3, y: 4), ComputerAction(action: .drag, element_token: "s0000002a:1", end_element_token: "s0000002a:2"),
                                  ComputerAction(action: .drag, element_token: "s0000002a:1", end_x: 5, end_y: 5, end_screen: true), ComputerAction(action: .type, text: "x"),
                                  ComputerAction(action: .set_value, element_token: "s0000002a:1"), ComputerAction(action: .hotkey, keys: "cmd+l"), ComputerAction(action: .scroll, text: "Down"),
                                  ComputerAction(action: .menu, text: "File > Save")]
    for action in have { #expect(AppControl.lacking(action.action, action.normalized) == nil, "\(action)") }
}

@Test @MainActor func aWindowActionIsAuditedAndNeverTakesTheFrontOrThePointer() async throws {
    let world = World(saveButton)
    let rows = OSAllocatedUnfairLock(initialState: [String]())
    let audit: AppControl.Audit = { action, summary, risk in
        rows.withLock { $0.append("\(action) \(risk.rawValue) | \(summary)") }
        return { result in rows.withLock { $0.append("done | \(result)") } }
    }
    let control = rig(world, audit: audit)
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "raise"))
    let call = try #require(await world.calls("set_window").last)
    #expect(call["delivery_mode"] == nil && call["operation"] == .string("raise"))
    let log = rows.withLock { $0 }
    #expect(log.count == 2 && log[0] == "window system | window app=Alpha text=raise" && log[1].hasPrefix("done | effect=confirmed"), "\(log)")
}

@Test @MainActor func theWindowListAndTheReadSayWhereTheWindowIsAndWhichConventionThatIs() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let list = try await control.execute(ComputerAction(action: .windows, app: "com.t.alpha"))
    #expect(list.contains("x,y WxH in screen points, origin at the top left of the main display") && list.contains("11 | Doc | 0,0 800x600 | on screen"), "\(list)")
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(look.contains("Window frame 0,0 800x600 in screen points, origin at the top left of the main display. On display 1 0,0 1440x900, usable 0,25 1440x875 (clear of the menu bar and Dock), scale 2x."), "\(look)")
    let second = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(second.split(separator: "\n")[1] == look.split(separator: "\n")[1], "the same window reads the same line, for the prompt cache")
}

@Test @MainActor func controlRowsCarryTheirPlaceInTheShownImageOnlyForAModelThatSeesIt() async throws {
    let buttons = (0..<8).map { World.Node(role: "AXButton", label: "Btn\($0)") }
    let world = World(buttons)
    await world.capturesScreenshots()
    let seeing = try await rig(world, seesImages: true).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(seeing.contains("| @30,13 50x15 | Btn0") && seeing.contains("| @30,33 50x15 | Btn1") && seeing.contains("@x,y WxH is its center and size in pixels of the screenshot"), "\(seeing)")
    let blind = try await rig(World(buttons)).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!blind.contains("@") && !blind.contains("pixels of the screenshot, as x and y"), "\(blind)")
}

@Test @MainActor func clickButtonCountAndModifiersAreForwardedAndBounded() throws {
    func call(_ a: ComputerAction) throws -> [String: JSONValue] { try AppControl.request(.click, a, token: "s00000001:1", pid: 101, window: 11, session: "s", capture: nil).args }
    let right = try call(ComputerAction(action: .click, button: .right, count: 2, modifiers: "cmd+shift"))
    #expect(right["button"] == .string("right") && right["count"] == .number(2) && right["modifier"] == .array([.string("cmd"), .string("shift")]), "\(right)")
    let plain = try call(ComputerAction(action: .click))
    #expect(plain["button"] == nil && plain["count"] == nil && plain["modifier"] == nil)
    #expect(try call(ComputerAction(action: .click, count: 9))["count"] == .number(3))
    #expect(try call(ComputerAction(action: .click, modifiers: "Option, Ctrl"))["modifier"] == .array([.string("option"), .string("ctrl")]))
    #expect(throws: NotPerformed.self) { try call(ComputerAction(action: .click, modifiers: "hyper")) }
}

@Test @MainActor func aDragBetweenElementsAndAHoverAreCallsOfTheirOwnAndBothMayBeBatchSteps() throws {
    let drag = try AppControl.request(.drag, ComputerAction(action: .drag, modifiers: "option"), token: "s00000001:1", pid: 101, window: 11, session: "s", capture: nil, endToken: "s00000001:2")
    #expect(drag.tool == "drag" && drag.args["element_token"] == .string("s00000001:1") && drag.args["end_element_token"] == .string("s00000001:2") && drag.args["modifier"] == .array([.string("option")]) && drag.args["from_x"] == nil)
    #expect(throws: NotPerformed.self) { try AppControl.request(.drag, ComputerAction(action: .drag), token: "s00000001:1", pid: 101, window: 11, session: "s", capture: nil) }
    let pixels = try AppControl.request(.drag, ComputerAction(action: .drag, x: 1, y: 2, end_x: 3, end_y: 4), token: nil, pid: 101, window: 11, session: "s", capture: "cap1")
    #expect(pixels.args["from_x"] == .number(1) && pixels.args["to_y"] == .number(4) && pixels.args["capture_id"] == .string("cap1"))
    let hover = try AppControl.request(.hover, ComputerAction(action: .hover, x: 10, y: 20), token: nil, pid: 101, window: 11, session: "s", capture: "cap1")
    #expect(hover.tool == "move_cursor" && hover.args["x"] == .number(10) && hover.args["y"] == .number(20) && hover.args["capture_id"] == .string("cap1"))
    let steps = [ComputerStep(action: .drag, element_token: "s00000001:1", end_element_token: "s00000001:2"), ComputerStep(action: .hover, x: 1, y: 2)]
    let batch = ComputerAction(action: .wait, steps: steps)
    #expect(AppControl.batchProblems(batch, steps.map { $0.asAction(in: batch) }).isEmpty)
    #expect(steps[0].asAction(in: batch).end_element_token == "s00000001:2")
}

@Test @MainActor func aDragFromOneElementToAnotherNeedsNoPixelsAndNeitherTokenAloneWillDo() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let first = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let (save, body) = (token("Save", in: first), token("Body", in: first))
    let reply = try await control.execute(ComputerAction(action: .drag, app: "com.t.alpha", element_token: save, end_element_token: body))
    let call = try #require(await world.calls("drag").last)
    #expect(effect(reply) == "confirmed" && call["element_token"] == .string(save) && call["end_element_token"] == .string(body) && call["from_x"] == nil, "\(reply)")
    let half = try await control.execute(ComputerAction(action: .drag, app: "com.t.alpha", element_token: save))
    #expect(wasRefused(half) && ActionVerdict.parse(half)?["error_code"]?.string == "invalid_argument", "\(half)")
    let again = try await relook(control)
    let batch = try await control.execute(ComputerAction(action: .wait, app: "com.t.alpha", steps: [ComputerStep(action: .drag, element_token: token("Save", in: again), end_element_token: token("Body", in: again))]))
    #expect(outcomes(batch) == ["ok"], "\(batch)")
}

@Test @MainActor func aHoverOnAnElementMovesTheAgentCursorThroughMoveCursor() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let first = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .hover, app: "com.t.alpha", element_token: token("Save", in: first)))
    let call = try #require(await world.calls("move_cursor").last)
    #expect(effect(reply) == "confirmed" && call["element_token"]?.string == token("Save", in: first) && call["delivery_mode"] == nil, "\(reply)")
}

// MARK: Default window, restore, open menu, hotkey fields

private let standard = "AXStandardWindow"

@Test @MainActor func theDefaultWindowIsTheStandardDocumentEvenWhenAUtilityWindowIsNearerOrLarger() async throws {
    let world = World(saveButton)
    await world.lists([World.window(21, "Siri Waveform Orb", subrole: "AXSystemDialog", width: 280, height: 168, z: 9), World.window(22, "", subrole: "AXFloatingWindow", width: 1400, height: 900, z: 8),
                       World.window(11, "Untitled 15", subrole: standard, main: true, z: 1)])
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(11) && look.contains("Used window 11 \"Untitled 15\" of 3 windows"), "\(look)")
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "center"))
    #expect(await world.calls("set_window").last?["window_id"] == .number(11), "window center moves the document, not the orb")
}

@Test func theBestDefaultWindowIsRankedStandardThenMainThenFocusedThenTitledThenLargerThenNearer() {
    func info(_ id: Int, title: String = "", subrole: String = "", main: Bool = false, focused: Bool = false, size: CGFloat = 300, z: Int = 0) -> AppControl.WindowInfo {
        AppControl.WindowInfo(id: id, title: title, layer: 0, onScreen: true, bounds: CGRect(x: 0, y: 0, width: size, height: size), zIndex: z, subrole: subrole, axMain: main, axFocused: focused)
    }
    func best(_ list: [AppControl.WindowInfo]) -> Int? { list.max { $0.rank.lexicographicallyPrecedes($1.rank) }?.id }
    #expect(best([info(1, title: "Orb", main: true, focused: true, size: 900, z: 9), info(2, subrole: standard)]) == 2)
    #expect(best([info(1, subrole: standard, focused: true, size: 900), info(2, subrole: standard, main: true)]) == 2)
    #expect(best([info(1, title: "A", subrole: standard, size: 900), info(2, subrole: standard, focused: true)]) == 2)
    #expect(best([info(1, subrole: standard, size: 900), info(2, title: "A", subrole: standard)]) == 2)
    #expect(best([info(1, title: "A", subrole: standard, size: 500), info(2, title: "B", subrole: standard, size: 400, z: 9)]) == 1)
    #expect(best([info(1, title: "A", subrole: standard, z: 1), info(2, title: "A", subrole: standard, z: 2)]) == 2)
}

@Test @MainActor func aWindowTheDriverDoesNotSayIsOnScreenIsNotTakenForOneThatIs() async throws {
    let world = World(saveButton)
    await world.lists([World.window(11, "Doc", onScreen: nil, subrole: "AXStandardWindow")])
    let control = rig(world)
    let list = try await control.execute(ComputerAction(action: .windows, app: "com.t.alpha"))
    #expect(list.contains("11 | Doc") && list.contains("hidden or on another Space") && !list.contains("on screen"), "\(list)")
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(wasRefused(look) && code(look) == "other_space", "\(look)")
}

@Test @MainActor func restoreWithNoWindowNamedBringsBackTheMinimizedWindowNotTheOneOnScreen() async throws {
    let world = World(saveButton)
    await world.lists([World.window(11, "Start Page", main: true, z: 5), World.window(12, "Apple", onScreen: false, minimized: true, z: 1)])
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let restore = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "restore"))
    let sent = try #require(await world.calls("set_window").last)
    #expect(sent["window_id"] == .number(12) && sent["operation"] == .string("restore") && effect(restore) == "confirmed", "\(restore)")
}

@Test @MainActor func restoreBringsBackTheWindowRickMinimizedLastAndSaysPlainlyWhenNoneIsMinimized() async throws {
    let world = World(saveButton)
    await world.lists([World.window(11, "Doc", z: 5), World.window(12, "A", onScreen: false, minimized: true, z: 3), World.window(13, "B", onScreen: false, minimized: true, z: 1)])
    let control = rig(world)
    for id in [12, 13] { _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", window: id, text: "minimize")) }
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "restore"))
    #expect(await world.calls("set_window").last?["window_id"] == .number(13), "the last one Rick minimized, not the one nearer the front")
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", text: "restore"))
    #expect(await world.calls("set_window").last?["window_id"] == .number(12), "then the other one")

    let shown = World(saveButton)
    await shown.lists([World.window(11, "Doc")])
    let none = try await rig(shown).execute(ComputerAction(action: .window, app: "com.t.alpha", text: "restore"))
    #expect(wasRefused(none) && code(none) == "not_minimized" && said(none).contains("no minimized window"), "\(none)")
    let named = try await rig(shown).execute(ComputerAction(action: .window, app: "com.t.alpha", window: 11, text: "restore"))
    #expect(wasRefused(named) && code(named) == "not_minimized" && said(named).contains("Window 11"), "\(named)")
    #expect(await shown.calls("set_window").isEmpty)
}

@Test @MainActor func aForegroundLaunchRestoresTheWindowRickMinimizedAndOtherwiseOnlyWhenNoDocumentIsShown() {
    func info(_ id: Int, onScreen: Bool = true, minimized: Bool = false, subrole: String = standard, z: Int = 0) -> AppControl.WindowInfo {
        AppControl.WindowInfo(id: id, title: "w\(id)", layer: 0, onScreen: onScreen, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), zIndex: z, minimized: minimized, subrole: subrole)
    }
    let shown = info(1, z: 5), away = info(2, onScreen: false, minimized: true), other = info(3, onScreen: false, minimized: true, z: 9)
    #expect(AppControl.surfaced([shown, away], minimizedByRick: [2])?.id == 2, "the only minimized window is the one Rick minimized")
    #expect(AppControl.surfaced([shown, away, other], minimizedByRick: [2])?.id == 1, "with two minimized and a document shown, the document stays")
    #expect(AppControl.surfaced([shown, away], minimizedByRick: [])?.id == 1)
    #expect(AppControl.surfaced([info(1, subrole: "AXSystemDialog"), away], minimizedByRick: [])?.id == 2, "a utility window is not a document")
    #expect(AppControl.surfaced([away, other], minimizedByRick: [])?.id == 3 && AppControl.surfaced([away, other], minimizedByRick: [2])?.id == 2)
    #expect(AppControl.surfaced([], minimizedByRick: [2]) == nil)
}

@Test @MainActor func aForegroundLaunchBringsForwardTheMinimizedWindowEvenWhenAnotherIsOnScreen() async throws {
    let gamma = RunningApp(name: "Gamma", bundleID: "com.t.gamma", pid: 301)
    let world = World(saveButton)
    await world.lists([World.window(11, "Start Page", pid: 301, main: true), World.window(12, "Apple", pid: 301, onScreen: false, minimized: true)])
    let forwarded = Tally()
    let control = rig(world, comeForward: { _, window in forwarded.add(window); return true }, extra: [gamma])
    _ = try await control.execute(ComputerAction(action: .window, app: "com.t.gamma", window: 12, text: "minimize"))
    _ = try await control.execute(ComputerAction(action: .launch, app: "com.t.gamma"))
    #expect(forwarded.values.first == 12)
}

@Test @MainActor func anOpenMenuTakesEscapeWithoutAReachableWindowAndANormalKeyStillNeedsOne() async throws {
    let world = World(saveButton)
    await world.lists([World.window(11, "Doc", onScreen: false, subrole: "AXStandardWindow"), World.window(31, "", layer: 101, width: 200, height: 300)])
    let control = rig(world)
    let escape = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "escape"))
    #expect(!wasRefused(escape) && code(escape) != "other_space", "\(escape)")
    #expect(await world.calls("press_key").count == 1)
    let letter = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
    #expect(wasRefused(letter) && code(letter) == "other_space", "\(letter)")
    let closed = World(saveButton)
    await closed.lists([World.window(11, "Doc", onScreen: false, subrole: "AXStandardWindow")])
    let none = try await rig(closed).execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "escape"))
    #expect(wasRefused(none) && code(none) == "other_space", "no menu is open, so the window is still required: \(none)")
}

@Test @MainActor func aShortcutIsNotRefusedForAPageFocusAccessibilityCannotReadButAPasteAndAPlainKeyAre() async throws {
    let world = World(saveButton)
    let control = rig(world, probe: { _, _ in nil }, chromium: { _ in true })
    let chord = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "cmd+n"))
    #expect(!wasRefused(chord), "\(chord)")
    #expect(await world.calls("hotkey").count == 1)
    let paste = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "cmd+v"))
    #expect(wasRefused(paste) && code(paste) == "field_unreadable", "a paste puts the clipboard into the focus: \(paste)")
    let plain = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(wasRefused(plain) && code(plain) == "field_unreadable" && hint(plain)?.contains("click the field") == true && !(hint(plain)?.contains("delivery_mode") ?? false), "\(plain)")
    let secure = try await rig(world, facts: FieldFacts(secure: true)).execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "cmd+n"))
    #expect(wasRefused(secure), "a readable secure field still stops every key: \(secure)")
}

@Test func aRefusalForAnUnreadableFieldHasANextStepFromItsCode() {
    let line = ActionReport(.object(["isError": .bool(true), "structuredContent": .object(["code": .string("field_unreadable"), "effect": .string("refused")]), "content": .array([])])).sentence("hotkey")
    #expect(line.contains("Next: choose the item with menu, or click the field first") && !line.contains("delivery_mode"), "\(line)")
}

@Test func onlyACommandOrControlChordIsAShortcutAndPasteIsNot() {
    for chord in ["cmd+n", "command+shift+t", "ctrl+a", "cmd+return"] { #expect(ComputerSafety.isShortcut(chord), "\(chord)") }
    for chord in ["return", "tab", "shift+a", "option+e", "cmd+v", "cmd+shift+v", "ctrl+v"] { #expect(!ComputerSafety.isShortcut(chord), "\(chord)") }
}

// MARK: Diff reads, batch nudge and pass-through fields

@Test @MainActor func aRepeatLookAtTheSameWindowSendsOnlyTheChangesAndAnotherViewReadsItWhole() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let again = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(again.contains("Only what changed since snapshot") && again.contains("nothing changed") && !again.contains("Save"), "\(again)")
    let narrowed = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", text: "Save"))
    #expect(narrowed.contains("Save") && !narrowed.contains("Only what changed"), "a different query is a different view: \(narrowed)")
    let reads = await world.calls("get_window_state")
    #expect(reads.map { $0["since"] } == [nil, .string("latest"), nil])
}

@Test func aSecondSingleActDrawsTheBatchHintOnceAndABatchStartsTheCountAgain() {
    var nudge = AppControl.BatchNudge()
    let act = ComputerAction(action: .press_key, keys: "tab")
    #expect(nudge.note(act) == nil)
    #expect(nudge.note(ComputerAction(action: .get_window_state)) == nil, "a read is not an act")
    #expect(nudge.note(act) == "Several single acts in a row: when the next ones are a predictable sequence on the screen you just read, put them in one steps batch.")
    #expect(nudge.note(act) == nil, "once per turn")
    var fresh = AppControl.BatchNudge()
    #expect(fresh.note(act) == nil && fresh.note(ComputerAction(action: .wait, steps: [ComputerStep(action: .press_key, keys: "tab")])) == nil && fresh.note(act) == nil, "a batch starts the count again")
}

@Test @MainActor func theBatchHintIsAppendedToTheSecondSingleActOfATurnOnly() async throws {
    let control = rig(World(saveButton))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let replies = [try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab")),
                   try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab")),
                   try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "tab"))]
    #expect(replies.map { $0.contains(AppControl.BatchNudge.text) } == [false, true, false])
}

@Test @MainActor func launchUrlsScrollByAndDragEndFieldsReachTheDriver() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .launch, app: "com.t.gamma", urls: ["https://example.com", "/tmp/a.txt"], args: ["--new-window"]))
    let launch = try #require(await world.calls("launch_app").last)
    #expect(launch["urls"] == .array([.string("https://example.com"), .string("/tmp/a.txt")]) && launch["additional_arguments"] == .array([.string("--new-window")]))
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .scroll, app: "com.t.alpha", element_token: token("Body", in: look), text: "down", amount: 99, by: "page"))
    let scroll = try #require(await world.calls("scroll").last)
    #expect(scroll["amount"] == .number(50) && scroll["by"] == .string("page"))
    let again = try await relook(control)
    _ = try await control.execute(ComputerAction(action: .drag, app: "com.t.alpha", element_token: token("Save", in: again), end_x: 1500, end_y: 40, end_screen: true, duration_ms: 400))
    let drag = try #require(await world.calls("drag").last)
    #expect(drag["to_x"] == .number(1500) && drag["end_screen"] == .bool(true) && drag["duration_ms"] == .number(400) && drag["end_element_token"] == nil)
}

@Test @MainActor func aDropOnTheTrashAsksLikeAnyDestructiveActAndADeclinedOneSendsNothing() async throws {
    let spots = [AppControl.DropSpot(pid: 90, bundleID: "com.apple.dock", name: "Dock", subrole: "AXTrashDockItem"),
                 AppControl.DropSpot(pid: 91, bundleID: "com.apple.finder", name: "Finder", windowTitle: "Trash")]
    for spot in spots {
        let world = World(saveButton)
        let prompts = ConsentLog()
        let control = rig(world, prompts: prompts, landing: { _ in spot })
        let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        let drop = ComputerAction(action: .drag, app: "com.t.alpha", element_token: token("Save", in: look), end_x: 1500, end_y: 40, end_screen: true)
        let sent = try await control.execute(drop)
        #expect(effect(sent) == "confirmed" && prompts.action.count == 1 && prompts.action[0].contains("Target: Trash"), "\(sent)")
        prompts.answer = false
        let fresh = ComputerAction(action: .drag, app: "com.t.alpha", element_token: token("Save", in: try await relook(control)), end_x: 1500, end_y: 40, end_screen: true)
        let declined = try await control.execute(fresh)
        let drags = await world.calls("drag").count
        #expect(wasRefused(declined) && prompts.action.count == 2 && drags == 1, "\(declined)")
    }
}

@Test @MainActor func aDropOnAnotherAppAsksAboutThatAppAndOnItsOwnWindowAsksNothing() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    prompts.extraSensitive = ["com.t.beta"]
    let other = AppControl.DropSpot(pid: 102, bundleID: "com.t.beta", name: "Beta")
    let there = rig(world, prompts: prompts, landing: { _ in other })
    let look = try await there.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let drop = ComputerAction(action: .drag, app: "com.t.alpha", element_token: token("Save", in: look), end_x: 1500, end_y: 40, end_screen: true)
    _ = try await there.execute(drop)
    #expect(prompts.sensitive.count == 1 && prompts.sensitive[0].contains("drop on Beta") && prompts.action.isEmpty, "\(prompts.sensitive)")
    prompts.sensitive = []
    prompts.answer = false
    let refused = try await there.execute(drop)
    let drags = await world.calls("drag").count
    #expect(wasRefused(refused) && drags == 1, "\(refused)")
    prompts.sensitive = []
    let home = rig(world, prompts: prompts)
    let again = try await home.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let inside = try await home.execute(ComputerAction(action: .drag, app: "com.t.alpha", element_token: token("Save", in: again), end_x: 1500, end_y: 40, end_screen: true))
    #expect(effect(inside) == "confirmed" && prompts.sensitive.isEmpty && prompts.action.isEmpty, "\(inside)")
}

@Test @MainActor func aDropPointThatCannotBeReadAsksAsDestructive() async throws {
    let prompts = ConsentLog()
    let control = rig(World(saveButton), prompts: prompts, landing: { _ in nil })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .drag, app: "com.t.alpha", element_token: token("Save", in: look), end_x: 1500, end_y: 40, end_screen: true))
    #expect(prompts.action.count == 1 && prompts.action[0].contains("could not read"))
}

@Test func onlyTheTrashDockItemOrFindersTrashWindowIsATrashDrop() {
    #expect(ComputerSafety.isTrashDrop(subrole: "AXTrashDockItem", bundleID: "com.apple.dock", windowTitle: ""))
    #expect(ComputerSafety.isTrashDrop(subrole: "", bundleID: "com.apple.finder", windowTitle: "Trash"))
    #expect(!ComputerSafety.isTrashDrop(subrole: "AXApplicationDockItem", bundleID: "com.apple.dock", windowTitle: ""))
    #expect(!ComputerSafety.isTrashDrop(subrole: "", bundleID: "com.apple.finder", windowTitle: "Documents"))
    #expect(!ComputerSafety.isTrashDrop(subrole: "", bundleID: "com.t.alpha", windowTitle: "Trash"))
}

@Test func aDragStepAndAScrollStepCarryTheirOwnEndScreenDurationAndBy() {
    let steps = [ComputerStep(action: .drag, element_token: "a", end_x: 1500, end_y: 40, end_screen: true, duration_ms: 400), ComputerStep(action: .scroll, text: "down", amount: 5, by: "page"),
                 ComputerStep(action: .scroll, text: "down", duration_ms: 0, by: "none")]
    let batch = ComputerAction(action: .wait, app: "com.t.alpha", steps: steps)
    let acts = steps.map { $0.asAction(in: batch) }
    #expect(acts[0].end_screen == true && acts[0].duration_ms == 400 && acts[0].endsOnScreenPoint)
    #expect(acts[1].by == "page" && acts[1].amount == 5)
    #expect(acts[2].unit.isEmpty && acts[2].duration_ms == nil, "placeholders in a step count as absent")
}

@Test func placeholderValuesOfTheNewFieldsCountAsAbsent() {
    let a = ComputerAction(action: .scroll, duration_ms: 0, by: "none", urls: ["none"], args: []).normalized
    #expect(a.unit.isEmpty && a.duration_ms == nil && a.urls == nil && a.args == nil)
}

@Test func aQueryOfWordsJoinedByABarMatchesAnyOfThem() {
    let hits = AppControl.ranked(["Save", "Open", "Close", "Print"], query: "open|clo", limit: 3) { $0 }
    #expect(hits.matched == 2 && Array(hits.items.prefix(2)) == ["Open", "Close"])
    #expect(AppControl.ranked(["a", "b"], query: "|", limit: 1) { $0 }.matched == 0)
}

@Test @MainActor func aWindowOnAnotherSpaceIsListedAsSuchAndNotAsHidden() {
    let away = AppControl.WindowInfo(id: 5, title: "Doc", layer: 0, onScreen: false, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), onCurrentSpace: false)
    #expect(AppControl.state(of: away) == "other Space")
    var unknown = away; unknown.onCurrentSpace = nil
    #expect(AppControl.state(of: unknown) == "hidden or on another Space")
    var minimized = away; minimized.minimized = true
    #expect(AppControl.state(of: minimized) == "minimized")
}

@Test func editingKeysInATextFieldAreNotRiskyButSendsAndRealDeletesAre() {
    let area = FieldFacts(textual: true), line = FieldFacts(textual: true, singleLine: true, web: true), none = FieldFacts()
    for chord in ["return", "enter", "backspace", "delete", "forwarddelete", "tab", "space", "shift+return", "option+delete"] {
        #expect(!AppControl.risksChord(chord, area, bundleID: "com.t.alpha"), "\(chord) in a text area edits it")
    }
    #expect(AppControl.risksChord("return", line, bundleID: "com.t.alpha") && !AppControl.risksChord("space", line, bundleID: "com.t.alpha") && !AppControl.risksChord("backspace", line, bundleID: "com.t.alpha"))
    #expect(AppControl.risksChord("cmd+return", area, bundleID: "com.t.alpha"), "Cmd-Return sends in a mail or a chat")
    #expect(AppControl.risksChord("return", area, bundleID: "com.apple.MobileSMS"), "a chat composer sends on Return")
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, armed: ["Send"]), bundleID: "com.t.alpha"), "a default button named Send")
    #expect(AppControl.risksChord("return", FieldFacts(armed: ["Delete"]), bundleID: "com.t.alpha") && !AppControl.risksChord("return", none, bundleID: "com.t.alpha"))
    for chord in ["backspace", "delete", "forwarddelete"] { #expect(AppControl.risksChord(chord, none, bundleID: "com.t.alpha"), "\(chord) on a list row or a file removes it") }
    for chord in ["cmd+delete", "cmd+backspace", "ctrl+delete"] { #expect(AppControl.risksChord(chord, area, bundleID: "com.t.alpha"), "\(chord)") }
    #expect(AppControl.risksChord("cmd+q", area, bundleID: "com.t.alpha"))
}

@Test @MainActor func typingLineBreaksAndEditingKeysIntoATextAreaAsksNothingButAFieldThatSubmitsStillDoes() async throws {
    let world = World(saveButton)
    let prompts = ConsentLog()
    let control = rig(world, prompts: prompts, facts: FieldFacts(textual: true))
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: "Hi\n\nBody\tcell\n"))
    #expect(said(typed).hasPrefix("Done: type") && prompts.action.isEmpty, "\(typed)")
    for key in ["return", "backspace", "delete", "tab"] { _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: key)) }
    #expect(prompts.action.isEmpty, "\(prompts.action)")

    let line = ConsentLog()
    let field = rig(World(saveButton), prompts: line, facts: FieldFacts(textual: true, singleLine: true, web: true))
    _ = try await field.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await field.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: "hello\n"))
    #expect(line.action.count == 1 && line.action[0].contains("shortcut RETURN"), "\(line.action)")
}

@Test @MainActor func returnInANativeSingleLineFieldAsksNothingButOneInAPageOrAMailComposeFieldDoes() async throws {
    let native = ConsentLog()
    let nameBox = rig(World(saveButton), prompts: native, facts: FieldFacts(textual: true, singleLine: true))
    _ = try await nameBox.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let typed = try await nameBox.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: "s00000001:1", text: "A1\n"))
    let pressed = try await nameBox.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(native.action.isEmpty && [typed, pressed].allSatisfy { said($0).hasPrefix("Done:") }, "a Name Box or a Save sheet's name field only commits itself: \(native.action)")
    for facts in [FieldFacts(textual: true, singleLine: true, web: true), FieldFacts(textual: true, singleLine: true, composes: true)] {
        let asked = ConsentLog()
        let field = rig(World(saveButton), prompts: asked, facts: facts)
        _ = try await field.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        _ = try await field.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
        #expect(asked.action.count == 1 && asked.action[0].contains("shortcut RETURN"), "\(facts): \(asked.action)")
    }
}

@Test func returnInASingleLineFieldIsRiskyOnlyWhereItSendsSomethingOutward() {
    let native = FieldFacts(textual: true, singleLine: true)
    for bundle in ["com.microsoft.Excel", "com.apple.TextEdit", "com.apple.finder", "com.apple.Notes"] {
        #expect(!AppControl.risksChord("return", native, bundleID: bundle), "\(bundle): a Name Box, a Save sheet name, a rename or a title only commits")
    }
    #expect(!AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true, addressBar: true), bundleID: "com.apple.Safari"), "an address bar navigates")
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true, web: true), bundleID: "com.apple.Safari"), "a page form field submits")
    #expect(!AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true, addressBar: true, web: true), bundleID: "com.apple.Safari"))
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true, composes: true), bundleID: "com.apple.mail"), "a Mail compose field")
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true), bundleID: "com.tinyspeck.slackmacgap"), "a chat app sends on Return")
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, armed: ["Erase"], singleLine: true), bundleID: "com.apple.finder"), "a default button named Erase still asks")
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, armed: ["Delete"], singleLine: true), bundleID: "com.apple.TextEdit"))
}

/// A node of a parent chain, which is all `AppControl.placement` reads.
private final class FakeRef: UIElementRef, @unchecked Sendable {
    let role: String
    var parent: FakeRef?
    init(role: String) { self.role = role }
    func node() -> UINode { UINode(role: role) }
    func children() -> [any UIElementRef] { [] }
    func related(_ attribute: String) -> (any UIElementRef)? { attribute == kAXParentAttribute ? parent : nil }
    func attribute(_ name: String) -> String? { name == kAXRoleAttribute ? role : nil }
}

/// A text field whose parents, innermost first, have `roles`.
private func fieldUnder(_ roles: [String]) -> FakeRef {
    let field = FakeRef(role: "AXTextField")
    _ = roles.reduce(field) { child, role in
        let parent = FakeRef(role: role)
        child.parent = parent
        return parent
    }
    return field
}

@Test func aSingleLineFieldIsPlacedInAPageFromItsParentsAndOnlyThenWhenItIsSingleLine() {
    #expect(AppControl.placement(of: fieldUnder(["AXGroup", "AXGroup", "AXWebArea", "AXWindow"]), role: "AXTextField", pid: 1).web)
    #expect(!AppControl.placement(of: fieldUnder(["AXGroup", "AXWindow"]), role: "AXTextField", pid: 1).web)
    let area = AppControl.placement(of: fieldUnder(["AXWebArea"]), role: "AXTextArea", pid: 1)
    #expect(!area.web && !area.composes, "only a single-line field is placed")
    #expect(!AppControl.placement(of: fieldUnder(["AXWebArea"]), role: "AXTextField", pid: 1).composes, "a page field is not a compose header")
    #expect(!AppControl.placement(of: nil, role: "AXTextField", pid: 1).web)
}

@Test @MainActor func aBrowsersAddressBarOpensAPageOnReturnWithoutAskingButAPageFieldStillAsks() async throws {
    let address = ConsentLog()
    let bar = rig(World(saveButton), prompts: address, facts: FieldFacts(textual: true, singleLine: true, addressBar: true))
    let look = try await bar.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let typed = try await bar.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Body", in: look), text: "en.wikipedia.org/wiki/Tokyo\n"))
    let again = try await bar.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha", amount: 50))
    let backslashN = try await bar.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Body", in: again), text: "en.wikipedia.org/wiki/Tokyo\\n"))
    let pressed = try await bar.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(address.action.isEmpty && [typed, backslashN, pressed].allSatisfy { said($0).hasPrefix("Done:") }, "\(address.action)")
    #expect(!AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true, addressBar: true), bundleID: "com.brave.Browser"))
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, singleLine: true, web: true), bundleID: "com.brave.Browser"), "a field inside a page can submit a form")
    #expect(AppControl.risksChord("return", FieldFacts(textual: true, armed: ["Delete"], singleLine: true, addressBar: true), bundleID: "com.brave.Browser"), "a destructive default button still asks")
    #expect(AppControl.risksChord("cmd+return", FieldFacts(textual: true, singleLine: true, addressBar: true), bundleID: "com.brave.Browser"))
}

@Test func theFieldABrowserTakesAddressesInIsToldFromAPageField() {
    for node in [UINode(role: "AXTextField", desc: "Address and search bar"), UINode(role: "AXTextField", identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"),
                 UINode(role: "AXTextField", identifier: "urlbar-input"), UINode(role: "AXTextField", title: "Location bar")] {
        #expect(ComputerSafety.isAddressField(node), "\(node)")
    }
    for node in [UINode(role: "AXTextField", desc: "Shipping address"), UINode(role: "AXSearchField", title: "Search"), UINode(role: "AXTextField")] {
        #expect(!ComputerSafety.isAddressField(node), "\(node)")
    }
}

@Test @MainActor func aCallThatNamesNoAppActsOnTheAppTheLastFinishedCallNamed() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let none = try await control.execute(ComputerAction(action: .hotkey, keys: "cmd+l"))
    #expect(wasRefused(none) && said(none).contains("Name an app by bundle ID or exact name"), "nothing has named an app yet: \(none)")
    _ = try await control.execute(ComputerAction(action: .windows, app: "com.t.alpha"))
    let key = try await control.execute(ComputerAction(action: .hotkey, keys: "cmd+l"))
    let typed = try await control.execute(ComputerAction(action: .type, text: "hello"))
    #expect(said(key).hasPrefix("Done: press") && said(typed).hasPrefix("Done: type"), "\(key) \(typed)")
    #expect(await world.calls("hotkey").first?["pid"]?.integer == 101)
}

@Test @MainActor func aMenuItemThatIsNotFoundIsARefusalThatMarksNoOutcomeUnknownAndListsTheMenu() async throws {
    let world = World(saveButton)
    await world.setOverride { name, _ in name == "invoke_menu" ? menuFailure("Menu item \"New\" was not found under File.") : nil }
    let control = rig(world)
    let missed = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New"))
    #expect(wasRefused(missed) && code(missed) == "menu_path_unavailable" && hint(missed)?.contains("menu with text \"File\" to list its items") == true && !missed.contains("outcome_unknown"), "\(missed)")
    let next = try await control.execute(ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "a"))
    #expect(said(next).hasPrefix("Done: press"), "the app is not suspect after a lookup that sent nothing: \(next)")

    let cut = World(saveButton)
    await cut.setOverride { name, _ in name == "invoke_menu" ? menuFailure("connection closed. It may have partially completed.") : nil }
    let broken = rig(cut)
    let failed = try await broken.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New"))
    #expect(effect(failed) == "unverifiable" && code(failed) == "outcome_unknown", "\(failed)")
}

@Test @MainActor func windowsAndAppsReadsClearAnAppWhoseOutcomeWasUnknown() async throws {
    for read in [ComputerOperation.windows, .apps] {
        let world = World(saveButton)
        await world.setOverride { name, _ in name == "invoke_menu" ? menuFailure("Choosing \"New\" failed with accessibility error -25204. It may have partly run.") : nil }
        let control = rig(world)
        _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        _ = try await control.execute(ComputerAction(action: .menu, app: "com.t.beta", text: "File > New"))
        let blocked = try await control.execute(ComputerAction(action: .menu, app: "com.t.beta", text: "File > New"))
        #expect(code(blocked) == "outcome_unknown", "an act on an app that is not the target reads nothing, so the mark stays: \(blocked)")
        _ = try await control.execute(ComputerAction(action: read, app: "com.t.beta"))
        let again = try await control.execute(ComputerAction(action: .menu, app: "com.t.beta", text: "File > New"))
        #expect(said(again).hasPrefix("Failed: menu") && !wasRefused(again), "\(read.rawValue) cleared it, so the menu was chosen: \(again)")
    }
}

@Test @MainActor func anAppThatShowsOnlyAPanelIsReadAndActedInThroughThePanel() async throws {
    let world = World(saveButton)
    await world.lists([World.window(13, "Use the New Version", layer: 8, width: 400, height: 200)])
    let control = rig(world)
    let list = try await control.execute(ComputerAction(action: .windows, app: "com.t.alpha"))
    #expect(list.contains("13 | Use the New Version") && list.contains("floating panel"), "\(list)")
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let polled = await world.calls("get_window_state").last?["window_id"]
    #expect(!wasRefused(look) && look.contains("snapshot") && polled == .number(13), "\(look)")
    let main = AppControl.WindowInfo(id: 1, title: "Doc", layer: 0, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
    let panel = AppControl.WindowInfo(id: 2, title: "Tip", layer: 3, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
    #expect(panel.isTarget && main.isTarget && !main.isPanel)
}

@Test @MainActor func aWindowServerLeftoverIsIgnoredAndOnlySpaceIdsProveAnotherSpace() async throws {
    let screens = [DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 25, width: 1440, height: 875), scale: 2)]
    func window(onScreen: Bool = false, minimized: Bool = false, subrole: String = "", space: Bool? = nil, y: CGFloat = 0) -> AppControl.WindowInfo {
        AppControl.WindowInfo(id: 9, title: "Notes", layer: 0, onScreen: onScreen, bounds: CGRect(x: 100, y: y, width: 600, height: 400), minimized: minimized, subrole: subrole, onCurrentSpace: space)
    }
    #expect(window(y: -358).isGhost(on: screens), "off screen, no Space, outside every display")
    #expect(window(subrole: "").isGhost(on: screens), "accessibility has no such window")
    #expect(!window(subrole: "AXStandardWindow").isGhost(on: screens), "hidden, but accessibility knows it and it is on a display")
    #expect(window(subrole: "AXStandardWindow", y: -358).isGhost(on: screens))
    #expect(!window(space: false).isGhost(on: screens) && !window(minimized: true, y: -358).isGhost(on: screens) && !window(onScreen: true, y: -358).isGhost(on: screens))
    let world = World(saveButton)
    await world.lists([World.window(11, "Notes", onScreen: false)])
    let control = rig(world)
    let list = try await control.execute(ComputerAction(action: .windows, app: "com.t.alpha"))
    #expect(list.contains("has no open window"), "\(list)")
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(!wasRefused(look) && look.contains("no window"), "falls back to the app: \(look)")
    let hidden = World(saveButton)
    await hidden.hideWindow()
    let other = try await rig(hidden, realPointer: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(code(other) == "other_space" && other.contains("is on another Space"), "space ids prove it: \(other)")
    let unproven = World(saveButton)
    await unproven.lists([World.window(11, "Doc", onScreen: false, subrole: "AXStandardWindow")])
    let maybe = try await rig(unproven, realPointer: false).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(code(maybe) == "other_space" && maybe.contains("hidden or on another Space"), "\(maybe)")
}

@Test func everyOptionalFieldOfTheSchemaIsOptionalAndAJunkValueCountsAsAbsent() throws {
    for schema in [ComputerAction.generationSchema, ComputerStep.generationSchema] {
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(schema)) as? [String: Any])
        let required = try #require(json["required"] as? [String])
        #expect(Set(required) == ["action"], "\(required)")
    }
    let a = ComputerAction(action: .press_key, app: "null", window: 0, element_token: "none", text: "", keys: "", end_element_token: "", modifiers: "none", by: "null").normalized
    #expect(a.app == nil && a.window == nil && a.element_token == nil && a.text == nil && a.keys == nil && a.end_element_token == nil && a.modifiers == nil && a.by == nil)
    #expect(a.fingerprint == ComputerAction(action: .press_key).fingerprint)
    let step = ComputerStep(action: .click, element_token: "s00000001:0")
    let act = step.asAction(in: ComputerAction(action: .wait, app: "com.t.alpha", window: 7, steps: [step]))
    #expect(act.appName == "com.t.alpha" && act.windowNumber == 7 && act.token == "s00000001:0" && act.body.isEmpty && act.keyChord.isEmpty && act.held.isEmpty)
}

@Test @MainActor func aMenuPopupIsNotReportedAsANewWindowButARealOneIs() async throws {
    let popup = AppControl.WindowInfo(id: 31, title: "", layer: 101, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 200, height: 300))
    let tiny = AppControl.WindowInfo(id: 32, title: "", layer: 0, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 20, height: 20))
    let sheet = AppControl.WindowInfo(id: 33, title: "", layer: 0, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 400, height: 300))
    let titled = AppControl.WindowInfo(id: 34, title: "Save", layer: 101, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 400, height: 300))
    #expect(popup.isPhantom && tiny.isPhantom && !sheet.isPhantom && !titled.isPhantom)
    let world = World(saveButton)
    await world.opensSecondWindowOnAction()
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let click = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(ActionVerdict.parse(click)?["new_windows"] != nil, "a titled window the click opened is still reported: \(click)")
    let popups = World(saveButton)
    await popups.opensPopupOnAction()
    let quiet = rig(popups)
    let first = try await quiet.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let after = try await quiet.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: first)))
    #expect(ActionVerdict.parse(after)?["new_windows"] == nil, "menu popups are not windows the model opened: \(after)")
}

@Test @MainActor func theHeaderOfAnAppReadWhoseWindowIsStillOpeningSaysWhatWasRead() async throws {
    let world = World(saveButton)
    await world.closeEveryWindow()
    let look = try await rig(world).execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(look.contains("no window listed yet (windows: 0)") && look.contains("a window that is still opening") && !look.contains("Rows are the app's menu bar"), "\(look)")
}

@Test @MainActor func aWindowActionIsNotRefusedByTheInputGuardOfAnotherApp() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let moved = try await control.execute(ComputerAction(action: .window, app: "com.t.beta", text: "frame", x: 10, y: 40, width: 600, height: 400))
    #expect(code(moved) != "target_mismatch", "window sends no input: \(moved)")
    let key = try await control.execute(ComputerAction(action: .press_key, app: "com.t.beta", keys: "a"))
    #expect(code(key) == "target_mismatch", "a key still goes only to the app of the last read: \(key)")
    let menu = try await control.execute(ComputerAction(action: .menu, app: "com.t.beta", text: "File > New"))
    #expect(code(menu) != "target_mismatch", "\(menu)")
}

@Test func aRowWhoseFrameIsNotFiniteGetsNoBoxAndNoPixelPoint() {
    let view = ModelView.whole(CGSize(width: 400, height: 300))
    let window = CGRect(x: 0, y: 0, width: 800, height: 600)
    for frame in [CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10)] {
        #expect(AppControl.box(of: SnapshotRow(token: "s00000001:1", role: "AXButton", label: "Go", frame: frame), window: window, view: view) == nil)
    }
    #expect(AppControl.box(of: SnapshotRow(token: "s00000001:1", role: "AXButton", label: "Go", frame: CGRect(x: 10, y: 10, width: 100, height: 30)), window: window, view: view)?.hasPrefix("@") == true)
}

// MARK: Before input

@Test @MainActor func everyActAsksTheDriverToPrepareItsWindowAimedAtTheElementOrPixel() async throws {
    let world = World(saveButton)
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
    let asked = await world.calls("prepare_target")
    #expect(asked.count == 2 && asked.allSatisfy { $0["pid"]?.integer == 101 && $0["window_id"]?.integer == 11 })
    #expect(asked[0]["screen_x"]?.double == 60 && asked[0]["screen_y"]?.double == 25, "the middle of the row: \(asked[0])")
    #expect(asked[1]["screen_x"] == nil && asked[1]["screen_y"] == nil, "a key aims at no point")
    let menu = try await control.execute(ComputerAction(action: .menu, app: "com.t.alpha", text: "File > New"))
    #expect(await world.calls("prepare_target").count == 2, "a menu belongs to the app and needs no window: \(menu)")
}

@Test @MainActor func aKeyActRightAfterAClearCheckOnTheSameFrontWindowDoesNotAskTheDriverAgain() async throws {
    let world = World(saveButton)
    let control = rig(world, frontmost: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "b"))
    #expect(await world.calls("prepare_target").count == 1, "the second key came a moment after a clear check")
    #expect(await world.calls("press_key").count == 2)
    let fresh = try await relook(control)
    _ = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: fresh)))
    #expect(await world.calls("prepare_target").count == 2, "an act aimed at an element is always checked")
}

@Test @MainActor func aWindowOpenedByTheLastActEndsTheClearCheckSoTheNextKeyIsCheckedAgain() async throws {
    let world = World(saveButton)
    await world.opensSecondWindowOnAction()
    let control = rig(world, frontmost: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "b"))
    #expect(await world.calls("prepare_target").count == 2, "a sheet may have opened, so the key is checked")
}

@Test @MainActor func aBlockedWindowIsNeverTakenForClearByALaterKey() async throws {
    let world = World(saveButton)
    await world.prepares(TargetPreparation(blockers: [.appModal(title: "Save changes?", defaultButton: "Save")]), text: "A sheet is open.")
    let control = rig(world, frontmost: true)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    for _ in 0..<2 { _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a")) }
    let prepared = await world.calls("prepare_target").count, tools = await world.tools
    #expect(prepared == 2 && !tools.contains("press_key"), "the sheet stops each key")
}

@Test @MainActor func theReadAfterAnActUsesTheWindowListTheActJustMade() async throws {
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
    #expect(await world.calls("list_windows").count == 3, "one for the first read, one before the act, one after it that the read of the window shares")
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    #expect(await world.calls("list_windows").count == 4, "a read the model asks for lists again")
}

@Test @MainActor func aKeyPressWaitsOnABusyAppForLessThanOtherInput() async throws {
    #expect(AppControl.keyIdleCeiling < .seconds(5))
    let world = World(saveButton)
    let control = rig(world, pulse: { _ in (busy: true, hash: 1) })
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let clock = ContinuousClock(), start = clock.now
    _ = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
    #expect(clock.now - start < .seconds(4), "a busy indicator that never clears is waited out for \(AppControl.keyIdleCeiling), not 5 s")
}

@Test @MainActor func aSystemDialogStopsTheActAndIsLeftToTheUser() async throws {
    let world = World(saveButton)
    await world.prepares(TargetPreparation(blockers: [.systemPrompt(owner: "UserNotificationCenter", title: "Rick would like to control this computer")]), text: "A system dialog is on screen.")
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(wasRefused(reply) && code(reply) == "system_prompt" && hint(reply)?.contains("ask the user to answer the macOS prompt") == true, "\(reply)")
    #expect(ActionVerdict.parse(reply)?["next_call"] == .null)
    #expect(await !world.tools.contains("click"))
}

@Test @MainActor func anAppDialogStopsTheActWithTheKeyThatAnswersItAndThatKeyIsNotHeldBack() async throws {
    let world = World(saveButton)
    await world.prepares(TargetPreparation(blockers: [.appModal(title: "Save changes?", defaultButton: "Save")]), text: "The app has a sheet open.")
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(wasRefused(reply) && code(reply) == "app_modal" && said(reply).contains("The app has a sheet or dialog open, \"Save changes?\"") && !reply.contains("covers that spot"), "\(reply)")
    let next = ActionVerdict.parse(reply)?["next_call"]
    #expect(next?["action"] == .string("press_key") && next?["keys"] == .string("return"), "\(reply)")
    #expect(await !world.tools.contains("click"))
    let answered = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(!wasRefused(answered), "\(answered)")
    await world.prepares(TargetPreparation(blockers: [.appModal(title: "", defaultButton: nil)]), text: "A dialog.")
    let again = try await relook(control)
    let plain = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: again)))
    #expect(ActionVerdict.parse(plain)?["next_call"]?["keys"] == .string("escape"), "\(plain)")
}

@Test @MainActor func aStoppingBlockerOfAnyOtherKindRefusesTheActWithBlockedAndTheDriversText() async throws {
    let world = World(saveButton)
    await world.answersPrepare(with: ComputerReply.success("Something else holds the window.", ["clear": .bool(false), "stops_act": .bool(true), "must_ask_user": .bool(false),
                                                                                                "blockers": .array([.object(["kind": .string("lock_screen"), "message": .string("Locked.")])])]))
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(wasRefused(reply) && code(reply) == "blocked" && reply.contains("Something else holds the window"), "\(reply)")
    #expect(ActionVerdict.parse(reply)?["next_call"]?["action"] == .string("get_window_state"), "\(reply)")
    #expect(await !world.tools.contains("click"))
    let key = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "return"))
    #expect(wasRefused(key) && code(key) == "blocked", "\(key)")
}

@Test @MainActor func anActOnARowOfTheSheetIsAllowedAndOneOnTheWindowUnderItIsRefusedWhateverItsBounds() async throws {
    let world = World([World.Node(role: "AXButton", label: "Don't Save", inSheet: true), World.Node(role: "AXTextField", label: "Name", inSheet: true), World.Node(role: "AXButton", label: "Behind"),
                       World.Node(role: "AXButton", label: "Help", inSheet: true, framed: false)])
    // Rows are 30 high every 40 points from y 10. The sheet's bounds hold the midpoint of "Behind", a row of the window under the sheet, so only the rows the sheet owns count, framed or not.
    await world.prepares(TargetPreparation(blockers: [.appModal(title: "Save as", defaultButton: "Save", bounds: CGRect(x: 0, y: 0, width: 200, height: 200))]), text: "The app has a sheet open.")
    let control = rig(world)
    var look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Name", in: look), text: "notes"))
    #expect(!wasRefused(typed) && !typed.contains("sheet open"), "typing into the sheet's own field: \(typed)")
    look = try await relook(control)
    let set = try await control.execute(ComputerAction(action: .set_value, app: "com.t.alpha", element_token: token("Name", in: look), text: "notes"))
    #expect(!wasRefused(set), "\(set)")
    look = try await relook(control)
    let dont = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Don't Save", in: look)))
    #expect(!wasRefused(dont), "\(dont)")
    #expect(await world.tools.contains("click"))
    look = try await relook(control)
    let help = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Help", in: look)))
    #expect(!wasRefused(help), "a sheet row with no frame is still the sheet's own: \(help)")
    look = try await relook(control)
    let behind = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Behind", in: look)))
    #expect(wasRefused(behind) && code(behind) == "app_modal" && ActionVerdict.parse(behind)?["next_call"]?["keys"] == .string("return"), "\(behind)")
    for keys in ["return", "escape"] {
        let answered = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: keys))
        #expect(!wasRefused(answered), "\(keys): \(answered)")
    }
    for refused in [ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"), ComputerAction(action: .hotkey, app: "com.t.alpha", keys: "cmd+s"), ComputerAction(action: .type, app: "com.t.alpha", text: "x")] {
        let reply = try await control.execute(refused)
        #expect(wasRefused(reply) && code(reply) == "app_modal", "\(refused.kind): \(reply)")
    }
}

@Test @MainActor func aSheetRowThatArrivesInADiffReadIsStillTheSheetsOwnAndTheWindowUnderItStaysRefused() async throws {
    let world = World([World.Node(role: "AXTextArea", label: "Body"), World.Node(role: "AXButton", label: "Behind"), World.Node(role: "AXTextField", label: "Name", inSheet: true)])
    await world.prepares(TargetPreparation(blockers: [.appModal(title: "Save as", defaultButton: "Save", bounds: CGRect(x: 0, y: 0, width: 200, height: 200))]), text: "The app has a sheet open.")
    await world.setDiff("since s00000001: 1 added, 0 changed, 0 removed.\n+ [3] AXButton \"Cancel\"", sheet: [3])
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let typed = try await control.execute(ComputerAction(action: .type, app: "com.t.alpha", element_token: token("Name", in: look), text: "notes"))
    #expect(!wasRefused(typed) && typed.contains("[3] AXButton"), "the act's own diff read brings the sheet's Cancel: \(typed)")
    func tokens(_ reply: String) -> String { String(reply.components(separatedBy: "tokens are ")[1].prefix(9)) }
    let cancel = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "\(tokens(typed)):3"))
    #expect(!wasRefused(cancel), "a row that came in by a diff is the sheet's own: \(cancel)")
    let name = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "\(tokens(cancel)):2"))
    #expect(!wasRefused(name), "a carried-over sheet row stays the sheet's own: \(name)")
    let behind = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: "\(tokens(name)):1"))
    #expect(wasRefused(behind) && code(behind) == "app_modal", "\(behind)")
}

@Test @MainActor func aStepOnAnotherAppDoesNotTakeTheBatchsWindowAndTheWindowAfterTheBatchIsTheLastStepsApp() async throws {
    let batch = ComputerAction(action: .wait, app: "com.t.alpha", window: 7, steps: [])
    #expect(ComputerStep(action: .press_key, app: "com.t.beta", keys: "tab").asAction(in: batch).windowNumber == 0)
    #expect(ComputerStep(action: .press_key, app: "com.t.alpha", keys: "tab").asAction(in: batch).windowNumber == 7)
    let world = World(saveButton)
    let control = rig(world)
    _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    await world.lists([World.window(11, "Doc", main: true, z: 5), World.window(12, "Other", z: 3)])
    let reply = try await control.execute(ComputerAction(action: .wait, steps: [ComputerStep(action: .press_key, app: "com.t.alpha", window: 12, keys: "tab")]))
    #expect(outcomes(reply) == ["ok"] && reply.contains("The window after the action"), "\(reply)")
    #expect(await world.calls("get_window_state").last?["window_id"]?.integer == 12, "the batch names no app or window, so the window read after it is the one its step acted in")
}

@Test @MainActor func aMinimizeOrCloseOfTheTargetReadsNoOtherWindowInItsPlaceAndSaysWhatIsLeft() async throws {
    for operation in ["minimize", "close"] {
        let world = World(saveButton)
        let control = rig(world)
        _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        await world.lists([World.window(11, "Doc", onScreen: false, minimized: true, main: true, z: 5), World.window(12, "Other", z: 3)])
        let reads = await world.calls("get_window_state").count
        let reply = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", window: 11, text: operation))
        let next = ActionVerdict.parse(reply)?["next_call"]
        #expect(await world.calls("get_window_state").count == reads && !reply.contains("The window after the action"), "no window was read in its place: \(reply)")
        #expect(next?["action"] == .string("windows") && reply.contains("Other") && reply.contains("no window was read"), "\(operation): \(reply)")
    }
}

@Test @MainActor func aMinimizeOrCloseThatIsOnlyDeliveredReadsTheSameWindowAndSaysItIsNotProven() async throws {
    let unproven: JSONValue = .object(["structuredContent": .object(["effect": .string("unverifiable"), "route": .string("accessibility")]), "content": .array([])])
    for (operation, left) in [("minimize", "minimized"), ("close", "closed")] {
        let both = [World.window(11, "Doc", main: true, z: 5), World.window(12, "Other", z: 3)]
        let there = World(saveButton)
        await there.setOverride { name, _ in name == "set_window" ? unproven : nil }
        let control = rig(there)
        _ = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        await there.lists(both)
        let reads = await there.calls("get_window_state").count
        let reply = try await control.execute(ComputerAction(action: .window, app: "com.t.alpha", window: 11, text: operation))
        #expect(effect(reply) == "unverifiable" && reply.contains("The window was sent to be \(left); not proven.") && !reply.contains("no window was read"), "\(reply)")
        let afterwards = await there.calls("get_window_state")
        #expect(afterwards.count == reads + 1 && afterwards.last?["window_id"]?.integer == 11, "the same window is read, and no other")
        #expect(ActionVerdict.parse(reply)?["next_call"] == .null, "\(reply)")

        let gone = World(saveButton)
        await gone.setOverride { name, _ in name == "set_window" ? unproven : nil }
        let blind = rig(gone)
        _ = try await blind.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        await gone.lists(both)
        await gone.listsAfterAct([World.window(12, "Other", z: 3)])
        let missing = try await blind.execute(ComputerAction(action: .window, app: "com.t.alpha", window: 11, text: operation))
        #expect(missing.contains("The window may be \(left), so no window was read") && missing.contains("Other") && ActionVerdict.parse(missing)?["next_call"]?["action"] == .string("windows"), "\(missing)")
        #expect(hint(missing)?.contains("below") == false, "no window is attached, so the hint does not point at one: \(missing)")
    }
}

@Test @MainActor func aWindowLeavesWhenItIsGoneOrMinimizedAndASheetThatWentAwayLeavesItsParent() {
    func info(_ id: Int, _ title: String, _ bounds: CGRect, minimized: Bool = false) -> AppControl.WindowInfo {
        AppControl.WindowInfo(id: id, title: title, layer: 0, onScreen: !minimized, bounds: bounds, minimized: minimized)
    }
    let main = info(11, "Doc", CGRect(x: 0, y: 0, width: 800, height: 600))
    let other = info(12, "Other", CGRect(x: 900, y: 0, width: 400, height: 300))
    let sheet = info(21, "", CGRect(x: 100, y: 0, width: 600, height: 300))
    #expect(AppControl.departure(of: main, before: [main, other], after: [other]) == "closed")
    #expect(AppControl.departure(of: main, before: [main], after: [info(11, "Doc", main.bounds, minimized: true)]) == "minimized")
    #expect(AppControl.departure(of: main, before: [main], after: [main]) == nil)
    #expect(AppControl.departure(of: sheet, before: [main, sheet], after: [main]) == nil, "the parent is where the model works next")
    #expect(AppControl.departure(of: sheet, before: [sheet], after: []) == "closed", "an untitled window with nothing around it is no sheet")
    let away = info(11, "Doc", main.bounds, minimized: true)
    #expect(AppControl.departure(of: away, before: [away], after: [away]) == nil, "already minimized is not something the click did")
    #expect(AppControl.departure(of: AppControl.WindowInfo(id: 0, title: "", layer: 0, onScreen: true, bounds: .zero), before: [], after: []) == nil, "the app has no window to leave")
}

@Test func theVerdictPointsBelowOnlyWhenTheWindowIsAttached() {
    let read = ActionVerdict.read(app: "Alpha", window: 11)
    let verdict = ActionVerdict.text(effect: "unverifiable", route: "ax", summary: "Done: click", hint: "Delivered, not proven. Check the window below before acting again.", next: read, code: nil)
    let rows = "\n\nThe window after the action:\nrow"
    let attached = ActionVerdict.settled(verdict + rows, windowAttached: true)
    #expect(ActionVerdict.parse(attached)?["next_call"] == .null && hint(attached)?.contains("the window below") == true && attached.hasSuffix(rows), "\(attached)")
    let alone = ActionVerdict.settled(verdict, windowAttached: false)
    #expect(ActionVerdict.parse(alone)?["next_call"]?["action"] == .string("get_window_state") && hint(alone)?.contains("below") == false && hint(alone)?.contains("get_window_state") == true, "\(alone)")
    let other = ActionVerdict.text(effect: "partial", route: "ax", summary: "stopped", hint: nil, next: ["action": .string("press_key"), "keys": .string("return")], code: nil)
    #expect(ActionVerdict.parse(ActionVerdict.settled(other, windowAttached: true))?["next_call"]?["keys"] == .string("return"), "only a bare read is redundant")
    #expect(ActionVerdict.settled("not a verdict", windowAttached: true) == "not a verdict")
}

@Test @MainActor func aHintPointsBelowOnlyWhenTheWindowWasReadAfterTheAct() async throws {
    let world = World(saveButton)
    await world.setOverride(answering(accessibilityReply()))
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let seen = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(effect(seen) == "unverifiable" && seen.contains("The window after the action") && hint(seen)?.contains("the window below") == true && ActionVerdict.parse(seen)?["next_call"] == .null, "\(seen)")

    let broken = World(saveButton)
    await broken.setOverride(answering(accessibilityReply()))
    await broken.breaksWindowListOnAction()
    let blind = rig(broken)
    let first = try await blind.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let unread = try await blind.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: first)))
    #expect(effect(unread) == "unverifiable" && unread.contains("could not be read") && hint(unread)?.contains("below") == false && ActionVerdict.parse(unread)?["next_call"]?["action"] == .string("get_window_state"), "\(unread)")
}

@Test @MainActor func theBatchLimitAndTheTypedLimitAreOneNumberEachInTheGuideTheDescriptionAndTheChecks() throws {
    let limit = AppControl.batchLimit, typed = NativeComputerInput.maxTypedCharacters.formatted(.number.locale(Locale(identifier: "en_US")))
    let schema = try #require(String(data: JSONEncoder().encode(ComputerAction.generationSchema), encoding: .utf8))
    let text = ComputerTool(control: { throw CancellationError() }).description
    #expect(schema.contains("Up to \(limit) click") && schema.contains("up to \(typed) characters") && text.contains("steps runs up to \(limit) click"), "the guide and the description carry the same numbers as the checks")
    let batch = "steps run in order and stop at the first failure. A step may name its own app and window; otherwise it takes the batch's. Tokens and pixels come from the read before the batch. Batch only a predictable sequence on the screen you just read."
    #expect(text.contains(batch) && schema.contains("Steps run in order and stop at the first failure. A step may name its own app and window; otherwise it takes the batch's. Tokens and pixels come from the read before the batch. Batch only a predictable sequence on the screen you just read."))
    #expect(text.contains("After a failed act, read the window returned, then switch mechanism: element_token, then menu or shortcut, then pixels. The same failure twice: change approach. Every route failed: report what is done and what is left."))
    #expect(!text.contains("screenshot below") && !schema.contains("screenshot below"))
    let long = AppControl.batchProblems(ComputerAction(action: .wait, steps: []), [ComputerAction(action: .type, app: "a", text: String(repeating: "x", count: NativeComputerInput.maxTypedCharacters + 1))])
    #expect(long.first?.contains("at most \(typed)") == true, "\(long)")
    #expect(AppControl.lacking(.type, ComputerAction(action: .type, app: "a"))?.message.contains("up to \(typed) characters") == true)
}

@Test @MainActor func aWindowThatOnlyCoversTheSpotIsSaidInTheReplyAndTheActGoesOn() async throws {
    let world = World(saveButton)
    let cover = TargetPreparation.Occluder(owner: "Notes", pid: 5, window: 77, title: "", bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
    await world.prepares(TargetPreparation(blockers: [.occluded(by: cover)]), text: "Notes's window (window 77) covers that spot.")
    let control = rig(world)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(!wasRefused(reply) && reply.contains("covers that spot"), "\(reply)")
    #expect(await world.tools.contains("click"))
}

@Test @MainActor func anActIsRefusedWhenTheCheckForDialogsFailsAndGoesOnWhenItIsClear() async throws {
    for failure in [World.refusal("invalid_argument", hint: "prepare_target needs pid and window_id."), .object(["isError": .bool(true)])] {
        let world = World(saveButton)
        await world.answersPrepare(with: failure)
        let control = rig(world)
        let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
        let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
        #expect(wasRefused(reply) && code(reply) == "prepare_failed" && said(reply).contains("Rick could not check the screen for dialogs before acting:"), "\(reply)")
        #expect(hint(reply)?.contains("read the window, then retry once") == true && ActionVerdict.parse(reply)?["next_call"]?["action"] == .string("get_window_state"), "\(reply)")
        #expect(await !world.tools.contains("click"), "nothing was sent")
    }
    let clear = World(saveButton)
    let control = rig(clear)
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let done = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    #expect(!wasRefused(done) && code(done) == nil, "\(done)")
}

@Test @MainActor func theComputerBudgetWarnsOnceAtEightyPercentOfItsCalls() async throws {
    let world = World(saveButton)
    let control = rig(world, budget: ComputerBudget(calls: 5))
    var warned: [Bool] = []
    for _ in 0..<5 {
        let reply = try await control.execute(ComputerAction(action: .press_key, app: "com.t.alpha", keys: "a"))
        warned.append(reply.contains("Computer budget 80% used: finish the current part, then report what is done, verified and left."))
    }
    #expect(warned == [false, false, false, true, false], "\(warned)")
}

@Test @MainActor func theComputerBudgetAlsoWarnsOnTimeAndAFreshBudgetStaysQuiet() throws {
    let budget = ComputerBudget(calls: 100, time: .milliseconds(100))
    #expect(budget.warning() == nil)
    try budget.spend()
    #expect(budget.warning() == nil)
    Thread.sleep(forTimeInterval: 0.09)
    #expect(budget.warning() != nil && budget.warning() == nil)
}

@Test @MainActor func aWindowOfAnotherAppThatStaysOnTopAfterTheAppIsBroughtForwardIsNamedWithAMoveThatClearsIt() async throws {
    let world = World(saveButton)
    let cover = TargetPreparation.Occluder(owner: "TextEdit", pid: 76, window: 67, title: "Importance of Sleep", bounds: CGRect(x: 0, y: 0, width: 300, height: 700))
    await world.prepares(TargetPreparation(blockers: [.occluded(by: cover)]), text: "TextEdit's window covers that spot.")
    await world.setOverride { name, _ in name == "click" ? World.refusal("target_occluded", hint: "Another app's window (pid 76) (window 67) is on top of that point") : nil }
    let forwarded = Tally()
    let control = rig(world, comeForward: { _, window in forwarded.add(window); return true })
    let look = try await control.execute(ComputerAction(action: .get_window_state, app: "com.t.alpha"))
    let before = forwarded.values.count, asked = await world.calls("prepare_target").count
    let reply = try await control.execute(ComputerAction(action: .click, app: "com.t.alpha", element_token: token("Save", in: look)))
    let checks = await world.calls("prepare_target").count
    #expect(forwarded.values.count == before + 1 && checks == asked + 2, "the app is brought forward and the check made again before the click")
    #expect(wasRefused(reply) && code(reply) == "target_occluded" && said(reply).contains("TextEdit's window \"Importance of Sleep\" is on top of Alpha's window 11"), "\(reply)")
    let next = ActionVerdict.parse(reply)?["next_call"]
    #expect(next?["action"] == .string("window") && next?["text"] == .string("move") && next?["window"]?.integer == 11 && next?["x"]?.double == 300 && next?["y"]?.double == 25, "\(reply)")
    #expect(hint(reply)?.contains("Never move or close the other app's window") == true)
}

@Test @MainActor func theTargetIsMovedBesideOrBelowTheCoveringWindowWithinTheVisibleFrameAndNowhereWhenNothingFits() {
    let displays = [DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 25, width: 1440, height: 875), scale: 2)]
    let window = CGRect(x: 100, y: 100, width: 800, height: 600)
    #expect(AppControl.clear(of: CGRect(x: 50, y: 50, width: 300, height: 700), window: window, displays: displays) == CGPoint(x: 350, y: 100), "to the right of it")
    #expect(AppControl.clear(of: CGRect(x: 0, y: 0, width: 1440, height: 200), window: window, displays: displays) == CGPoint(x: 100, y: 200), "a band across the top leaves the room under it")
    #expect(AppControl.clear(of: CGRect(x: 400, y: 50, width: 1000, height: 700), window: window, displays: displays) == nil, "every place beside it still meets it")
    #expect(AppControl.clear(of: CGRect(x: 0, y: 0, width: 1440, height: 900), window: window, displays: displays) == nil, "a window over the whole display leaves no room")
    #expect(AppControl.clear(of: CGRect(x: 0, y: 0, width: 10, height: 10), window: window, displays: []) == nil)
}

@Test @MainActor func aLaunchThatOpenedAFileIsAboutTheWindowTitledForItElseTheNewestItCreated() {
    func doc(_ id: Int, _ title: String, z: Int = 0) -> AppControl.WindowInfo { AppControl.WindowInfo(id: id, title: title, layer: 0, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), zIndex: z) }
    let sleep = doc(47667, "Importance of Sleep", z: 9), lisbon = doc(47670, "Rick test lisbon wlz4pwas.rtf", z: 1)
    #expect(AppControl.opened(in: [sleep, lisbon], before: [47667], files: ["/tmp/rick-eval/Rick test lisbon wlz4pwas.rtf"])?.id == 47670)
    #expect(AppControl.opened(in: [sleep, doc(47670, "Rick test lisbon wlz4pwas - Edited", z: 1)], before: [47667], files: ["file:///tmp/x/Rick%20test%20lisbon%20wlz4pwas.rtf"])?.id == 47670, "an extension the app hides, and an address")
    #expect(AppControl.opened(in: [sleep, lisbon], before: [47667, 47670], files: ["/tmp/Importance of Sleep.rtf"])?.id == 47667, "a document that was already open is only brought forward")
    #expect(AppControl.opened(in: [sleep, doc(47680, "Untitled", z: 2), doc(47690, "Other", z: 1)], before: [47667], files: ["/tmp/none.txt"])?.id == 47690, "no title matches, so the newest window")
    #expect(AppControl.opened(in: [sleep], before: [47667], files: []) == nil && AppControl.opened(in: [], before: [], files: ["/tmp/a.txt"]) == nil)
}

@Test @MainActor func aLaunchSaysWhichWindowsTheAppRestoredOnItsOwnAndIsSilentWhenThereAreNone() {
    func doc(_ id: Int, _ title: String) -> AppControl.WindowInfo { AppControl.WindowInfo(id: id, title: title, layer: 0, onScreen: true, bounds: CGRect(x: 0, y: 0, width: 800, height: 600)) }
    let said = AppControl.restored([doc(1, "Untitled 14"), doc(2, "")], made: nil, app: "TextEdit")
    #expect(said?.contains("TextEdit restored 2 existing window(s): \"Untitled 14\", (no title).") == true && said?.contains("File > New (cmd+N)") == true && said?.contains("did not create") == true, "\(said ?? "")")
    #expect(AppControl.restored([doc(1, "a"), doc(2, "b")], made: doc(2, "b"), app: "TextEdit")?.contains("restored 1 existing") == true, "the window made for a file it was handed is not restored")
    #expect(AppControl.restored([doc(2, "b")], made: doc(2, "b"), app: "TextEdit") == nil && AppControl.restored([], made: nil, app: "TextEdit") == nil)
    #expect(AppControl.restored((1...5).map { doc($0, "d\($0)") }, made: nil, app: "X")?.contains("and 2 more") == true, "only three titles are listed")
}

@Test @MainActor func aLaunchWithAFileReadsTheWindowOfThatFileNotTheOneTheAppAlreadyHadInFront() async throws {
    let gamma = RunningApp(name: "Gamma", bundleID: "com.t.gamma", pid: 301)
    let world = World(saveButton)
    await world.lists([World.window(11, "Importance of Sleep", pid: 301, main: true, z: 9), World.window(12, "Rick test lisbon.rtf", pid: 301, main: true, z: 1)])
    let control = rig(world, extra: [gamma])
    let reply = try await control.execute(ComputerAction(action: .launch, app: "com.t.gamma", urls: ["/tmp/Rick test lisbon.rtf"]))
    #expect(await world.calls("get_window_state").last?["window_id"] == .number(12), "\(reply)")
    #expect(reply.contains("\"12 | Rick test lisbon.rtf\",\"11 | Importance of Sleep\"") || reply.contains("\"12 | Rick test lisbon.rtf\", \"11 | Importance of Sleep\""), "the opened window leads the list: \(reply)")
}

@Test @MainActor func windowsWithNoAppListsTheFrontAppAndAWindowCallWithoutTextShowsAnExample() async throws {
    let front = RunningApp(name: "Zed", bundleID: "com.t.zed", pid: 401, frontmost: true)
    let world = World(saveButton)
    let reply = try await rig(world, extra: [front]).execute(ComputerAction(action: .windows))
    #expect(!wasRefused(reply) && reply.contains("Windows of Zed"), "\(reply)")
    let none = try await rig(World(saveButton)).execute(ComputerAction(action: .windows))
    #expect(wasRefused(none) && said(none).contains("Name an app"), "no app is in front: \(none)")
    let bare = try await rig(world).execute(ComputerAction(action: .window, app: "com.t.alpha"))
    #expect(wasRefused(bare) && code(bare) == "invalid_argument" && said(bare).contains("for example window with text \"center\""), "\(bare)")
}
