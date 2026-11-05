import CoreGraphics
import Foundation
import os
import Testing
@testable import RChat
@testable import RComputer

private func json(_ text: String) -> JSONValue { try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

/// A browser that answers each DevTools command from a table and remembers what it was sent. Nothing leaves the process.
private final class FakeBrowserLink: @unchecked Sendable {
    struct Command: Equatable {
        var method: String
        var session: String?
        var params: JSONValue
    }

    private let lock = OSAllocatedUnfairLock(initialState: [Command]())
    private let replies: [String: JSONValue]
    private let failing: Set<String>
    private let silent: Set<String>
    private let continuation: AsyncStream<Data>.Continuation
    let incoming: AsyncStream<Data>

    init(replies: [String: JSONValue] = [:], failing: Set<String> = [], silent: Set<String> = []) {
        self.replies = replies; self.failing = failing; self.silent = silent
        (incoming, continuation) = AsyncStream<Data>.makeStream()
    }

    var commands: [Command] { lock.withLock { $0 } }
    var methods: [String] { commands.map(\.method) }

    var link: ComputerCDPLink {
        ComputerCDPLink(send: { [self] data in
            let message = try JSONDecoder().decode(JSONValue.self, from: data)
            let method = message["method"]?.string ?? ""
            lock.withLock { $0.append(Command(method: method, session: message["sessionId"]?.string, params: message["params"] ?? .null)) }
            guard !silent.contains(method), let id = message["id"]?.integer else { return }
            let reply: JSONValue = failing.contains(method)
                ? .object(["id": .int(id), "error": .object(["message": .string("refused \(method)")])])
                : .object(["id": .int(id), "result": replies[method] ?? .object([:])])
            continuation.yield(try JSONEncoder().encode(reply))
        }, incoming: incoming, close: { [continuation] in continuation.finish() })
    }

    func cdp() -> ComputerCDP { ComputerCDP(link) }
}

private enum Page {
    static let pid: pid_t = getpid()
    static let window = 41
    static let frame = CGRect(x: 100, y: 80, width: 900, height: 700)

    static let replies: [String: JSONValue] = [
        "Target.getTargets": json(#"{"targetInfos":[{"targetId":"T1","type":"page","title":"Docs","url":"https://example.com/"},{"targetId":"W","type":"service_worker"}]}"#),
        "Browser.getWindowForTarget": json(#"{"windowId":7,"bounds":{"left":101,"top":80,"width":900,"height":699}}"#),
        "Target.attachToTarget": json(#"{"sessionId":"S1"}"#),
        "Runtime.evaluate": json(#"{"result":{"value":"visible"}}"#),
        "Accessibility.getFullAXTree": json(#"{"nodes":[{"nodeId":"1","ignored":false,"role":{"value":"button"},"name":{"value":"Save"},"backendDOMNodeId":10,"frameId":"F"}]}"#),
        "DOMSnapshot.captureSnapshot": json(#"{"strings":["BUTTON"],"documents":[{"nodes":{"backendNodeId":[10],"nodeName":[0]},"layout":{"nodeIndex":[0],"bounds":[[10,10,40,20]],"styles":[[]]}}]}"#),
        "Page.getLayoutMetrics": json(#"{"cssVisualViewport":{"pageX":0,"pageY":0,"clientWidth":900,"clientHeight":700}}"#),
        "Target.getTargetInfo": json(#"{"targetInfo":{"url":"https://example.com/","title":"Docs"}}"#),
        "DOM.getBoxModel": json(#"{"model":{"content":[10,10,50,10,50,30,10,30]}}"#),
        "DOM.resolveNode": json(#"{"object":{"objectId":"O1"}}"#),
        "Runtime.callFunctionOn": json(#"{"result":{"value":true}}"#),
        "Page.navigate": json(#"{"frameId":"F"}"#)
    ]
}

private struct Rig {
    let browser: FakeBrowserLink
    let dom: NativeWindowDOM

    init(owned: Bool = true, bounds: CGRect = Page.frame, browser: FakeBrowserLink = FakeBrowserLink(replies: Page.replies)) {
        let host = ChromiumHost()
        if owned { host.adopt(OwnedBrowser(pid: Page.pid, endpoint: URL(string: "ws://127.0.0.1:9/devtools/browser/x")!, profile: nil)) }
        let windows = FakeWindows(frames: [Page.window: ComputerWindowFrame(pid: Page.pid, bounds: bounds, isOnScreen: true)])
        self.browser = browser
        dom = NativeWindowDOM(host: host, windows: windows, connect: { _ in browser.cdp() }, pause: { _ in })
    }

    func call(_ tool: String, _ arguments: [String: JSONValue], session: String = "s") async throws -> JSONValue {
        let request = ComputerInputRequest(tool: tool, arguments: ComputerArguments(arguments), session: session, target: nil)
        switch tool {
        case "browser_prepare": return try await dom.browserPrepare(request)
        case "get_browser_state": return try await dom.browserState(request)
        case "browser_click": return try await dom.browserClick(request)
        default: return try await dom.browserNavigate(request)
        }
    }

    /// Binds the window and reads the tab, so the next call can name a ref.
    func readTab() async throws {
        _ = try await call("get_browser_state", ["pid": .int(Int(Page.pid)), "window_id": .int(Page.window)])
        _ = try await call("get_browser_state", ["target_id": .string("b1"), "tab_id": .string("t1"), "snapshot_format": .string("semantic_v2")])
    }
}

private func data(_ reply: JSONValue) -> JSONValue { reply["structuredContent"] ?? .null }
private func code(_ reply: JSONValue) -> String? { data(reply)["code"]?.string }

@Test func commandsAreMatchedToTheirRepliesAndABrowserErrorSurfaces() async throws {
    let browser = FakeBrowserLink(replies: ["A": json(#"{"v":1}"#)], failing: ["B"])
    let cdp = browser.cdp()
    #expect(try await cdp.send("A")["v"]?.integer == 1)
    await #expect(throws: ComputerCDPError(message: "refused B")) { try await cdp.send("B") }
}

@Test func aCommandTheBrowserNeverAnswersTimesOutAndAClosedLinkFailsWhatIsWaiting() async throws {
    let silent = FakeBrowserLink(silent: ["A"])
    let cdp = silent.cdp()
    await #expect(throws: ComputerCDPError(message: "A timed out.")) { try await cdp.send("A", timeout: .milliseconds(30)) }
    let closing = Task { try await cdp.send("A", timeout: .seconds(30)) }
    try await Task.sleep(for: .milliseconds(30))
    await cdp.close()
    await #expect(throws: ComputerCDPError.self) { try await closing.value }
    await #expect(throws: ComputerCDPError(message: "The browser is not running.")) { try await cdp.send("A") }
}

@Test func onlyALoopbackDevToolsEndpointIsEverDialled() throws {
    #expect(DevToolsEndpoint.parse("9222\n/devtools/browser/abc\n")?.absoluteString == "ws://127.0.0.1:9222/devtools/browser/abc")
    #expect(DevToolsEndpoint.parse("9222") == nil)
    #expect(DevToolsEndpoint.parse("0\n/devtools/browser/abc") == nil)
    #expect(throws: ComputerCDPError.self) { try ComputerWebSocket.link(to: URL(string: "ws://example.com:9222/devtools/browser/abc")!) }
    #expect(throws: ComputerCDPError.self) { try ComputerWebSocket.link(to: URL(string: "wss://127.0.0.1:9222/devtools/browser/abc")!) }
}

@Test func theIsolatedBrowserStartsWithItsOwnProfileAndAnEphemeralDebugPort() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-host-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let launched = OSAllocatedUnfairLock(initialState: [String]())
    let host = ChromiumHost(launch: { _, arguments in
        launched.withLock { $0 = arguments }
        let profile = arguments.first { $0.hasPrefix("--user-data-dir=") }.map { String($0.dropFirst("--user-data-dir=".count)) }!
        try "4242\n/devtools/browser/guid\n".write(toFile: profile + "/DevToolsActivePort", atomically: true, encoding: .utf8)
        return getpid()
    }, applications: { [URL(fileURLWithPath: "/Applications/Fake.app")] }, profileRoot: { root })
    let browser = try await host.launchIsolated()
    #expect(browser.endpoint.absoluteString == "ws://127.0.0.1:4242/devtools/browser/guid")
    #expect(launched.withLock { $0 }.contains("--remote-debugging-port=0"))
    #expect(browser.profile?.path.hasPrefix(root.path) == true)
    #expect(host.browser(pid: browser.pid) === browser)
}

@Test func withoutAnInstalledBrowserNothingIsLaunched() async throws {
    let host = ChromiumHost(launch: { _, _ in Issue.record("launched"); return 0 }, applications: { [] }, profileRoot: { FileManager.default.temporaryDirectory })
    await #expect(throws: ComputerRefusal.self) { try await host.launchIsolated() }
}

@Test func prepareNeedsLaunchConsentAndAFreshProfileAndNeverAttachesToTheUsersBrowser() async throws {
    let rig = Rig()
    #expect(code(try await rig.call("browser_prepare", [:])) == "browser_requires_setup")
    #expect(code(try await rig.call("browser_prepare", ["allow_launch": .bool(true)])) == "browser_consent_required")
    #expect(code(try await rig.call("browser_prepare", ["strategy": .string("attach")])) == "browser_route_unavailable")
    #expect(code(try await rig.call("browser_prepare", ["allow_launch": .bool(true), "profile": .object(["mode": .string("isolated_new")]), "delivery_mode": .string("foreground")])) == "foreground_unavailable")
    #expect(rig.browser.commands.isEmpty)
}

@Test func aWindowBindsOnlyWhenOneDevToolsWindowHasItsFrame() async throws {
    let rig = Rig()
    let bound = data(try await rig.call("get_browser_state", ["pid": .int(Int(Page.pid)), "window_id": .int(Page.window)]))
    #expect(bound["binding_quality"] == .string("exact"))
    #expect(bound["target_id"] == .string("b1"))
    #expect(bound["tabs"]?.array?.count == 1)
    #expect(bound["tabs"]?.array?.first?["tab_id"] == .string("t1"))
    #expect(bound["tabs"]?.array?.first?["active"] == .bool(true))

    #expect(code(try await Rig(owned: false).call("get_browser_state", ["pid": .int(Int(Page.pid)), "window_id": .int(Page.window)])) == "browser_requires_setup")
    let moved = Rig(bounds: Page.frame.offsetBy(dx: 300, dy: 0))
    #expect(code(try await moved.call("get_browser_state", ["pid": .int(Int(Page.pid)), "window_id": .int(Page.window)])) == "browser_wrong_target_refused")
}

@Test func aTabReadReturnsTheSnapshotRefsTheDomToolParses() async throws {
    let rig = Rig()
    try await rig.readTab()
    let read = data(try await rig.call("get_browser_state", ["target_id": .string("b1"), "tab_id": .string("t1"), "snapshot_format": .string("semantic_v2")]))
    #expect(read["target_id"] == .string("b1"))
    #expect(read["tab_id"] == .string("t1"))
    #expect(read["snapshot"]?["format"] == .string("semantic_v2"))
    #expect(read["page"]?["url"] == .string("https://example.com/"))
    let ref = try #require(read["refs"]?.array?.first)
    #expect(ref["ref"] == .string("p2:0"))
    #expect(ref["role"] == .string("button"))
    #expect(ref["name"] == .string("Save"))
    #expect(ref["actions"] == .array([.string("click")]))
}

@Test func aDomEventClickDispatchesInThePageAndNeverUsesTrustedInput() async throws {
    let rig = Rig()
    try await rig.readTab()
    let reply = data(try await rig.call("browser_click", ["target_id": .string("b1"), "tab_id": .string("t1"), "ref": .string("p1:0"), "input_route": .string("dom_event")]))
    #expect(reply["route"] == .string("dom_event"))
    #expect(reply["effect"] == .string("unverifiable"))
    #expect(rig.browser.methods.contains("Runtime.callFunctionOn"))
    #expect(!rig.browser.methods.contains("Input.dispatchMouseEvent"))
}

@Test func aTrustedClickPressesAndReleasesAtTheBoxCenterInsideFocusEmulation() async throws {
    let rig = Rig()
    try await rig.readTab()
    let reply = data(try await rig.call("browser_click", ["target_id": .string("b1"), "tab_id": .string("t1"), "ref": .string("p1:0")]))
    #expect(reply["route"] == .string("trusted"))
    let tail = rig.browser.commands.suffix(4)
    #expect(tail.map(\.method) == ["Emulation.setFocusEmulationEnabled", "Input.dispatchMouseEvent", "Input.dispatchMouseEvent", "Emulation.setFocusEmulationEnabled"])
    #expect(tail.map { $0.params["type"]?.string }.compactMap { $0 } == ["mousePressed", "mouseReleased"])
    #expect(tail.dropFirst().first?.params["x"]?.double == 30)
    #expect(tail.dropFirst().first?.params["y"]?.double == 20)
    #expect(tail.allSatisfy { $0.session == "S1" })
}

@Test func aRefFromAnOlderSnapshotIsRefusedBeforeAnythingIsClicked() async throws {
    let rig = Rig()
    try await rig.readTab()
    let before = rig.browser.commands.count
    let reply = try await rig.call("browser_click", ["target_id": .string("b1"), "tab_id": .string("t1"), "ref": .string("p9:0")])
    #expect(code(reply) == "browser_ref_stale")
    #expect(rig.browser.commands.count == before)
    #expect(code(try await rig.call("browser_click", ["target_id": .string("b1"), "tab_id": .string("t1"), "ref": .string("p1:0")], session: "other")) == "browser_binding_stale")
}

@Test func navigationIsLimitedToWebSchemesAndRetiresEveryRef() async throws {
    let rig = Rig()
    try await rig.readTab()
    #expect(code(try await rig.call("browser_navigate", ["target_id": .string("b1"), "tab_id": .string("t1"), "url": .string("file:///etc/passwd")])) == "invalid_argument")
    #expect(!rig.browser.methods.contains("Page.navigate"))
    let reply = data(try await rig.call("browser_navigate", ["target_id": .string("b1"), "tab_id": .string("t1"), "url": .string("https://example.org/")]))
    #expect(reply["refs_invalidated"] == .bool(true))
    #expect(code(try await rig.call("browser_click", ["target_id": .string("b1"), "tab_id": .string("t1"), "ref": .string("p1:0")])) == "browser_ref_stale")
}

@Test func theArbitraryPageToolStaysUnavailable() async throws {
    let reply = try await NativeWindowDOM().page(ComputerInputRequest(tool: "page", arguments: ComputerArguments([:]), session: "s", target: nil))
    #expect(code(reply) == "browser_unavailable")
}

@Test func theNativeFactoryRegistersPidAddressedInputAndDevToolsDom() async throws {
    let driver = RickComputerDriver.native()
    #expect(driver.input is NativeComputerInput)
    #expect(driver.dom is NativeWindowDOM)
    #expect(driver.keyFocus is KeyFocusGuard)
}
