@testable import RChat
import AppKit
import Testing

private func observation() -> DesktopObservation {
    let context = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let window = DesktopWindow(id: 7, bundleID: "com.fixture", pid: 321, title: "Fixture", frame: CGRect(x: 0, y: 0, width: 400, height: 200))
    return DesktopObservation(window: window, image: context.makeImage()!,
                              elements: [DesktopElement(ref: "tok-1", role: "AXButton", label: "Save", frame: CGRect(x: 10, y: 10, width: 100, height: 40))])
}

@MainActor private func route(_ args: DesktopArguments, traits: AppTraits = AppTraits(), skylight: SkyLightGate.Status = .untested) throws -> [RungPlan] {
    try CUADesktopDriver.route(args, observation: observation(), captureID: "cap", sessionID: "s", traits: traits, skylight: skylight)
}

private func rungs(_ plans: [RungPlan]) -> [Rung] { plans.filter { $0.call != nil }.map(\.rung) }

@MainActor private final class FakeDispatch {
    var calls: [String] = []
    var script: [String: RungOutcome]
    var failing: Set<String> = []
    init(_ script: [String: RungOutcome]) { self.script = script }
    func send(_ tool: String, _ arguments: [String: JSONValue]) async throws -> RungOutcome {
        let tag = arguments["element_token"] != nil ? "\(tool)#ax" : tool
        calls.append(tag)
        if failing.contains(tag) { throw SoftFailure("driver exploded") }
        return script[tag] ?? .delivered
    }
}

@Test @MainActor func ladderTriesRungsInOrderAndStopsAtTheFirstDelivery() async throws {
    let fake = FakeDispatch(["click#ax": .skipped("ax refused"), "click": .skipped("window event refused"), "press_key": .delivered])
    let plans: [RungPlan] = [.send(.pidKey, "press_key", [:]), .send(.windowEvent, "click", [:]), .send(.ax, "click", ["element_token": .string("t")]), .skip(.cdp, "not Chromium")]
    let used = try await ActionLadder.run("click", plans: plans, dispatch: fake.send)
    #expect(used == .pidKey)
    #expect(fake.calls == ["click#ax", "click", "press_key"])
    let early = FakeDispatch([:])
    let first = try await ActionLadder.run("click", plans: plans, dispatch: early.send)
    #expect(first == .ax)
    #expect(early.calls == ["click#ax"])
}

@Test @MainActor func ladderRefusesWithEveryRungNamedAndNothingSent() async {
    let fake = FakeDispatch(["click": .skipped("background_unavailable: Electron")])
    let plans: [RungPlan] = [.skip(.ax, "no pressable element"), .skip(.cdp, "not Chromium"), .send(.windowEvent, "click", [:]), .skip(.pidKey, "not a keystroke")]
    do {
        _ = try await ActionLadder.run("click", plans: plans, dispatch: fake.send)
        Issue.record("A ladder with no delivering rung must refuse")
    } catch let refusal as LadderRefusal {
        #expect(refusal.attempts.map(\.rung) == [.ax, .cdp, .windowEvent, .pidKey])
        #expect(!refusal.mayHaveSent)
        let text = refusal.localizedDescription
        #expect(text.contains("windowEvent: background_unavailable: Electron") && text.contains("no pressable element") && text.contains("Nothing was sent"))
        #expect(fake.calls == ["click"])
    } catch { Issue.record("Wrong error \(error)") }
}

@Test @MainActor func ladderStopsWithoutRetryWhenARungFailsAfterDispatch() async {
    let fake = FakeDispatch([:])
    fake.failing = ["click#ax"]
    let plans: [RungPlan] = [.send(.ax, "click", ["element_token": .string("t")]), .send(.windowEvent, "click", [:])]
    do {
        _ = try await ActionLadder.run("click", plans: plans, dispatch: fake.send)
        Issue.record("A failed rung must end the ladder")
    } catch let refusal as LadderRefusal {
        #expect(refusal.mayHaveSent)
        #expect(refusal.localizedDescription.contains("driver exploded") && refusal.localizedDescription.contains("Observe before"))
        #expect(fake.calls == ["click#ax"])
    } catch { Issue.record("Wrong error \(error)") }
}

@Test @MainActor func ladderPropagatesCancellationUntouched() async {
    let task = Task { @MainActor in
        let fake = FakeDispatch([:])
        try await Task.sleep(for: .seconds(5))
        return try await ActionLadder.run("click", plans: [.send(.ax, "click", [:])], dispatch: fake.send)
    }
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled work must not run") } catch { #expect(error is CancellationError) }
}

@Test @MainActor func clickPrefersAnAccessibilityPressOverAPixelEvent() throws {
    let plans = try route(.init(operation: .click, x: 100, y: 50))
    #expect(plans.map(\.rung) == [.ax, .cdp, .windowEvent, .pidKey])
    let press = try #require(plans[0].call)
    #expect(press.arguments["element_token"] == .string("tok-1") && press.arguments["x"] == nil && press.arguments["y"] == nil)
    #expect(plans[1].skip == "not a Chromium app")
    #expect(plans[2].call?.arguments["x"] == .number(100))
    #expect(plans[3].skip != nil)
    let off = try route(.init(operation: .click, x: 700, y: 350))
    #expect(off[0].call == nil && off[0].skip?.contains("no pressable") == true)
    #expect(try route(.init(operation: .click, x: 100, y: 50), traits: AppTraits(isChromium: true))[1].skip?.contains("browser tool") == true)
}

@Test @MainActor func keystrokesUseThePidKeyRungAndNeverRequestForeground() throws {
    let key = try route(.init(operation: .key, text: "RETURN"))
    #expect(rungs(key) == [.pidKey])
    #expect(key[2].skip == "keystrokes are not pointer events")
    for args in [DesktopArguments(operation: .click, x: 100, y: 50), .init(operation: .rightClick, x: 5, y: 5), .init(operation: .scroll, x: 5, y: 5, amount: 80),
                 .init(operation: .drag, x: 5, y: 5, endX: 90, endY: 90), .init(operation: .typeText, text: "hi"), .init(operation: .key, text: "TAB")] {
        for plan in try route(args) { #expect(plan.call?.arguments["delivery_mode"] == nil || plan.call?.arguments["delivery_mode"] == .string("background")) }
    }
}

@Test @MainActor func aBrokenSkyLightVerdictDisablesWindowEventsAndPidKeysButNotAccessibility() throws {
    let broken = SkyLightGate.Status.broken("macOS 27.0.1 broke it")
    let click = try route(.init(operation: .click, x: 100, y: 50), skylight: broken)
    #expect(rungs(click) == [.ax])
    #expect(click[2].skip?.contains("macOS 27.0.1 broke it") == true)
    #expect(rungs(try route(.init(operation: .key, text: "A"), skylight: broken)).isEmpty)
    #expect(rungs(try route(.init(operation: .scroll, x: 5, y: 5, amount: 80), skylight: .untested)) == [.windowEvent])
    #expect(rungs(try route(.init(operation: .scroll, x: 5, y: 5, amount: 80), skylight: .verified)) == [.windowEvent])
}

@Test func skyLightGateKeysOnTheMacOSAndDriverPair() {
    let os = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1)
    #expect(SkyLightGate.status(os: os, driver: CUADriverPackage.pinnedVersion) == .untested)
    #expect(SkyLightGate.status(os: OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0), driver: CUADriverPackage.pinnedVersion) == .untested)
    guard case .broken(let why) = SkyLightGate.status(os: os, driver: "0.39.0") else { Issue.record("An unpinned driver must be blocked"); return }
    #expect(why.contains("0.39.0") && why.contains(CUADriverPackage.pinnedVersion))
    let recorded: [String: SkyLightGate.Status] = ["27.0.1|\(CUADriverPackage.pinnedVersion)": .verified, "27.1.0|\(CUADriverPackage.pinnedVersion)": .broken("no")]
    #expect(SkyLightGate.status(os: os, driver: CUADriverPackage.pinnedVersion, verdicts: recorded) == .verified)
    #expect(SkyLightGate.status(os: OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0), driver: CUADriverPackage.pinnedVersion, verdicts: recorded) == .broken("no"))
}

@Test @MainActor func driverRefusalsAreSkippedButFailuresAndForegroundAreNot() throws {
    let refused = JSONValue.object(["structuredContent": .object(["effect": .string("refused"), "code": .string("background_unavailable")]),
                                    "content": .array([.object(["type": .string("text"), "text": .string("scroll needs the app in front")])])])
    #expect(CUADesktopDriver.refusalReason(refused)?.contains("background_unavailable: scroll needs the app in front") == true)
    #expect(CUADesktopDriver.refusalReason(.object(["structuredContent": .object(["error": .object(["code": .string("background_occluded")])])])) != nil)
    #expect(CUADesktopDriver.refusalReason(.object(["structuredContent": .object(["effect": .string("confirmed")])])) == nil)
    #expect(CUADesktopDriver.refusalReason(.object(["isError": .bool(true)])) == nil)
    #expect(throws: SoftFailure.self) { try CUADesktopDriver.requireSuccess(.object(["structuredContent": .object(["delivery": .object(["actual": .string("foreground")])])])) }
}

@Test func knownFailuresAreRefusedBeforeAnyInput() {
    let electron = AppTraits(isChromium: true, isElectron: true)
    #expect(KnownFailures.refusal(.scroll, key: "", traits: electron)?.contains("background_unavailable") == true)
    #expect(KnownFailures.refusal(.drag, key: "", traits: electron)?.contains("inspector") == true)
    #expect(KnownFailures.refusal(.click, key: "", traits: electron) == nil)
    #expect(KnownFailures.refusal(.scroll, key: "", traits: AppTraits()) == nil)
    #expect(KnownFailures.refusal(.click, key: "", traits: AppTraits(isGame: true)) != nil)
    #expect(KnownFailures.refusal(.click, key: "", traits: AppTraits(isHidden: true)) != nil)
    #expect(KnownFailures.refusal(.observe, key: "", traits: AppTraits(isHidden: true)) == nil)
    for chord in ["CMD+L", "cmd+shift+]", "CTRL+TAB", "command+3", "ALT+CMD+LEFT"] {
        #expect(KnownFailures.refusal(.key, key: chord, traits: AppTraits())?.contains("steals focus") == true, Comment(rawValue: chord))
    }
    for chord in ["RETURN", "CMD+A", "TAB", "CMD+SHIFT+L"] { #expect(KnownFailures.refusal(.key, key: chord, traits: AppTraits()) == nil, Comment(rawValue: chord)) }
}

@Test func keysAreRefusedUnlessTheTargetWindowHoldsFocus() {
    let target = CGRect(x: 100, y: 100, width: 800, height: 600)
    #expect(KeyFocusGuard.refusal(target: target, focusedWindow: nil, siblings: 1) != nil)
    #expect(KeyFocusGuard.refusal(target: target, focusedWindow: target.offsetBy(dx: 1, dy: -1), siblings: 3) == nil)
    #expect(KeyFocusGuard.refusal(target: target, focusedWindow: CGRect(x: 40, y: 40, width: 500, height: 300), siblings: 2)?.contains("another window") == true)
    #expect(KeyFocusGuard.refusal(target: target, focusedWindow: CGRect(x: 40, y: 40, width: 500, height: 300), siblings: 1) == nil)
}

@Test func focusMovingDuringBackgroundInputIsDetected() {
    #expect(!FocusStealGuard.moved(before: 10, after: 10))
    #expect(FocusStealGuard.moved(before: 10, after: 321))
    #expect(FocusStealGuard.moved(before: nil, after: 321))
}

@Test func overlayGeometryHandlesNegativeOriginsAndRemovedDisplays() {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let left = CGRect(x: -1920, y: -100, width: 1920, height: 1080)
    #expect(OverlayGeometry.cocoaPoint(CGPoint(x: -500, y: 200), primaryHeight: 900) == CGPoint(x: -500, y: 700))
    #expect(OverlayGeometry.clamped(CGPoint(x: -500, y: 300), to: [primary, left]) == CGPoint(x: -500, y: 300))
    #expect(OverlayGeometry.clamped(CGPoint(x: -500, y: 300), to: [primary]) == CGPoint(x: 0, y: 300))
    #expect(OverlayGeometry.clamped(CGPoint(x: 5000, y: 5000), to: [primary]) == CGPoint(x: 1439, y: 899))
    #expect(OverlayGeometry.clamped(CGPoint(x: 1, y: 1), to: []) == CGPoint(x: 1, y: 1))
    let size = CGSize(width: 300, height: 60)
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: CGPoint(x: -900, y: 400), visibleFrames: [primary, left], margin: 16) == CGPoint(x: -316, y: 904))
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: CGPoint(x: 5, y: 5), visibleFrames: [primary, left], margin: 16) == CGPoint(x: 1124, y: 824))
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: CGPoint(x: 9999, y: 9999), visibleFrames: [primary], margin: 16) == CGPoint(x: 1124, y: 824))
    let tiny = CGRect(x: 0, y: 0, width: 200, height: 40)
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: .zero, visibleFrames: [tiny], margin: 16) == CGPoint(x: 0, y: 0))
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: .zero, visibleFrames: [], margin: 16) == nil)
}

// MARK: CDP rung for Rick's own browser

private struct FakeBrowser: OwnBrowserInput {
    var pid: pid_t?
    var processID: pid_t? { get async { pid } }
    func deliver(_ input: PageInput) async throws -> PageInputOutcome { .delivered }
}

private let own = AppTraits(isChromium: true, isOwnBrowser: true)

@Test @MainActor func aBrowserRickStartedGetsCDPInputBeforeAnyWindowEvent() throws {
    let plans = try route(.init(operation: .click, x: 700, y: 350), traits: own)
    #expect(rungs(plans) == [.cdp, .windowEvent])
    let call = try #require(plans[1].call)
    #expect(call.tool == PageInput.tool)
    #expect(PageInput(wire: call.arguments) == .click(x: 350, y: 175, right: false, count: 1))
    #expect(PageInput(wire: try #require(try route(.init(operation: .rightClick, x: 0, y: 0), traits: own)[1].call).arguments) == .click(x: 0, y: 0, right: true, count: 1))
    #expect(PageInput(wire: try #require(try route(.init(operation: .doubleClick, x: 80, y: 40), traits: own)[1].call).arguments) == .click(x: 40, y: 20, right: false, count: 2))
}

@Test @MainActor func cdpTakesTextKeysAndScrollsAndRefusesWhatPagesCannotTake() throws {
    func input(_ args: DesktopArguments) throws -> PageInput? { try route(args, traits: own)[1].call.flatMap { PageInput(wire: $0.arguments) } }
    #expect(try input(.init(operation: .typeText, text: "hello")) == .type("hello", x: nil, y: nil))
    #expect(try input(.init(operation: .typeText, x: 80, y: 40, text: "hi")) == .type("hi", x: 40, y: 20))
    #expect(try input(.init(operation: .key, text: "RETURN")) == .key("return", modifiers: []))
    #expect(try input(.init(operation: .key, text: "SHIFT+TAB")) == .key("tab", modifiers: ["shift"]))
    #expect(try input(.init(operation: .scroll, x: 80, y: 40, amount: 120)) == .scroll(x: 40, y: 20, deltaY: 120))
    let command = try route(.init(operation: .key, text: "CMD+A"), traits: own)
    #expect(command[1].call == nil && command[1].skip?.contains("browser itself") == true)
    #expect(try route(.init(operation: .drag, x: 5, y: 5, endX: 50, endY: 50), traits: own)[1].skip?.contains("not sent over CDP") == true)
}

@Test @MainActor func aChromiumAppRickDidNotStartNeverGetsTheCDPRung() throws {
    for traits in [AppTraits(isChromium: true), AppTraits(isChromium: true, isElectron: true), AppTraits()] {
        for operation in [DesktopOperation.click, .scroll, .typeText, .key] {
            let plan = try route(.init(operation: operation, x: 100, y: 50, text: "RETURN", amount: 40), traits: traits)[1]
            #expect(plan.rung == .cdp && plan.call == nil)
        }
    }
}

@Test func onlyTheBrowserRickLaunchedIsOwnedByPid() async {
    let chromium = AppTraits(isChromium: true)
    #expect(await CUADesktopDriver.owns(FakeBrowser(pid: 500), pid: 500, traits: chromium))
    #expect(await !CUADesktopDriver.owns(FakeBrowser(pid: 500), pid: 501, traits: chromium))
    #expect(await !CUADesktopDriver.owns(FakeBrowser(pid: nil), pid: 500, traits: chromium))
    #expect(await !CUADesktopDriver.owns(FakeBrowser(pid: 500), pid: 500, traits: AppTraits()))
    #expect(await !CUADesktopDriver.owns(nil, pid: 500, traits: chromium))
}

@Test @MainActor func theLadderSendsToCDPFirstAndFallsThroughToTheWindowEventWhenCDPSkips() async throws {
    let plans = try route(.init(operation: .click, x: 700, y: 350), traits: own)
    let delivered = FakeDispatch([PageInput.tool: .delivered])
    #expect(try await ActionLadder.run("click", plans: plans, dispatch: delivered.send) == .cdp)
    #expect(delivered.calls == [PageInput.tool])
    let skipped = FakeDispatch([PageInput.tool: .skipped("on the toolbar"), "click": .delivered])
    #expect(try await ActionLadder.run("click", plans: plans, dispatch: skipped.send) == .windowEvent)
    #expect(skipped.calls == [PageInput.tool, "click"])
}

@Test @MainActor func aCDPFailureEndsTheLadderWithoutRetryingOnAWindowEvent() async throws {
    let fake = FakeDispatch([:])
    fake.failing = [PageInput.tool]
    do { _ = try await ActionLadder.run("click", plans: try route(.init(operation: .click, x: 700, y: 350), traits: own), dispatch: fake.send); Issue.record("must refuse") }
    catch let refusal as LadderRefusal { #expect(refusal.mayHaveSent && fake.calls == [PageInput.tool]) }
}
