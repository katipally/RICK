import CoreGraphics
import Darwin
import Foundation
import RChat

/// Reads and drives the page of a browser window over DevTools. Only browsers Rick started itself are reachable: the window is bound by pid, then
/// matched to exactly one DevTools window by its frame, and anything else is refused rather than guessed.
actor NativeWindowDOM: RickWindowDOM {
    static let schemes: Set<String> = ["http", "https", "about"]
    /// How far a DevTools window frame may differ from the WindowServer frame, in points, and still be the same window.
    static let frameTolerance: CGFloat = 3
    static let maxTabs = 30
    static let maxTargets = 60
    /// Chromium needs a moment to apply focus emulation before a trusted click.
    static let focusEmulationSettle = Duration.milliseconds(25)
    static let trustedRoute = "trusted"
    static let domEventRoute = "dom_event"

    private struct Binding {
        let id: String
        let session: String
        let browser: OwnedBrowser
        let windowID: Int
        var tabs: [String: Tab]
    }

    private struct Tab {
        let id: String
        let targetID: String
    }

    private struct Attachment {
        let connection: ObjectIdentifier
        let session: String
    }

    private struct TabSnapshot {
        let id: String
        /// The backend node each ref index stands for.
        let nodes: [Int: Int]
    }

    private let host: ChromiumHost
    private let windows: any ComputerWindows
    private let connect: @Sendable (URL) async throws -> ComputerCDP
    private let pause: @Sendable (Duration) async throws -> Void
    private var connections: [pid_t: ComputerCDP] = [:]
    private var bindings: [String: Binding] = [:]
    private var attachments: [String: Attachment] = [:]
    private var snapshots: [String: TabSnapshot] = [:]
    private var counters = (target: 0, tab: 0, snapshot: 0)

    init(host: ChromiumHost = .shared, windows: any ComputerWindows = SystemComputerWindows(),
         connect: @escaping @Sendable (URL) async throws -> ComputerCDP = { ComputerCDP(try ComputerWebSocket.link(to: $0)) },
         pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.host = host; self.windows = windows; self.connect = connect; self.pause = pause
    }

    // MARK: browser_prepare

    func browserPrepare(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            if let strategy = args.values["strategy"], strategy != .null {
                throw ComputerRefusal("browser_route_unavailable", "Rick drives only an isolated browser it starts itself. Attaching to the user's own browser profile is not supported.")
            }
            try rejectForeground(args)
            guard args.bool("allow_launch") == true else {
                throw ComputerRefusal("browser_requires_setup", "No browser Rick owns is available. Pass allow_launch=true and profile {\"mode\":\"isolated_new\"} to start a separate browser with an empty profile.")
            }
            guard args.values["profile"]?["mode"]?.string == "isolated_new" else {
                throw ComputerRefusal("browser_consent_required", "Acting setup needs profile.mode=isolated_new: a fresh profile with none of the user's cookies or sign-ins.")
            }
            let browser = try await host.launchIsolated()
            return ComputerReply.success("browser_prepare: endpoint available. Launched a separate Rick-owned Chromium process; no existing browser process was touched.", [
                "status": .string("ok"), "prepared": .bool(true), "action": .string("launched_isolated_browser"),
                "message": .string("Launched a separate Rick-owned isolated Chromium process; no existing browser process was modified or terminated."),
                "endpoint_ownership": .object(["method": .string("rick_launched_profile"), "owner_pid": .int(Int(browser.pid)), "loopback": .bool(true)]),
                "prepared_pid": .int(Int(browser.pid)),
                "side_effects": .object(["launched_browser": .bool(true), "created_profile": .bool(true), "reused_driver_profile": .bool(false)]),
                "attachment": .null,
                "lifecycle": .object(["owner": .string("rick"), "process_ends_with_rick": .bool(true), "profile_persists_after_session": .bool(false)])
            ])
        }
    }

    // MARK: get_browser_state

    func browserState(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            if let target = args.string("target_id") { return try await snapshot(request, target: target) }
            guard let pid = args.pid, let window = args.int("window_id") else {
                throw ComputerRefusal("invalid_argument", "get_browser_state needs pid and window_id to bind a window, or target_id and tab_id to read a tab.")
            }
            return try await bind(pid: pid, window: window, session: request.session)
        }
    }

    private func bind(pid: pid_t, window: Int, session: String) async throws -> JSONValue {
        guard let browser = host.browser(pid: pid) else {
            throw ComputerRefusal("browser_requires_setup", "pid \(pid) is not a browser Rick started, and Rick does not attach to the user's own browser. Start an isolated one with browser_prepare (allow_launch, profile isolated_new), then bind its window.")
        }
        guard let frame = windows.frame(of: window), frame.pid == pid else {
            throw ComputerRefusal("window_target_not_found", "window_id \(window) is not a window of pid \(pid).", next: "list_windows")
        }
        let cdp = try await connection(for: browser)
        let targets = try await pageTargets(cdp)
        var grouped: [Int: (bounds: CGRect, targets: [JSONValue])] = [:]
        for target in targets.prefix(Self.maxTargets) {
            guard let id = target["targetId"]?.string,
                  let reply = try? await cdp.send("Browser.getWindowForTarget", ["targetId": .string(id)]),
                  let windowID = reply["windowId"]?.integer, let bounds = Self.rect(reply["bounds"]) else { continue }
            grouped[windowID, default: (bounds, [])].targets.append(target)
        }
        let matches = grouped.values.filter { Self.sameFrame($0.bounds, frame.bounds) }
        guard matches.count == 1, let match = matches.first else {
            throw ComputerRefusal(matches.isEmpty ? "browser_wrong_target_refused" : "browser_binding_ambiguous",
                                  matches.isEmpty ? "No DevTools window of this browser has the frame of window \(window), so it cannot be bound exactly. No heuristic target will be controlled."
                                                  : "More than one DevTools window has the frame of window \(window), so the binding is ambiguous.")
        }
        counters.target += 1
        let targetID = "b\(counters.target)"
        var tabs: [String: Tab] = [:]
        var listed: [JSONValue] = []
        var nativeTitle = ""
        for target in match.targets.prefix(Self.maxTabs) {
            guard let id = target["targetId"]?.string else { continue }
            counters.tab += 1
            let tab = Tab(id: "t\(counters.tab)", targetID: id)
            tabs[tab.id] = tab
            let active = await isVisible(cdp, tab, binding: targetID)
            let title = target["title"]?.string ?? ""
            if active || nativeTitle.isEmpty { nativeTitle = title }
            listed.append(.object(["tab_id": .string(tab.id), "title": .string(title), "url": .string(target["url"]?.string ?? ""), "active": .bool(active)]))
        }
        for old in bindings.values where old.browser.pid == pid && old.windowID == window && old.session == session { forget(old.id) }
        bindings[targetID] = Binding(id: targetID, session: session, browser: browser, windowID: window, tabs: tabs)
        return ComputerReply.success("bound target \(targetID) (exact) with \(tabs.count) tab(s)", [
            "status": .string("ok"), "mode": .string("bind"), "target_id": .string(targetID), "binding_quality": .string("exact"),
            "binding_route": .string("native_cdp_window"), "endpoint_transport": .string("websocket"), "endpoint_access_class": .string("loopback"),
            "mutation_allowed": .bool(true), "native_title": .string(nativeTitle), "tabs": .array(listed)
        ])
    }

    private func snapshot(_ request: ComputerInputRequest, target targetID: String) async throws -> JSONValue {
        let args = request.arguments
        guard let tabID = args.string("tab_id") else {
            throw ComputerRefusal("browser_tab_required", "Reading a tab needs the tab_id from the bind reply.")
        }
        if let format = args.string("snapshot_format"), format != "semantic_v2" {
            throw ComputerRefusal("invalid_argument", "snapshot_format must be \"semantic_v2\".")
        }
        let live = try await resolve(target: targetID, tab: tabID, session: request.session)
        let cdp = live.cdp, session = live.cdpSession
        async let tree = cdp.send("Accessibility.getFullAXTree", session: session)
        async let dom = cdp.send("DOMSnapshot.captureSnapshot", ["computedStyles": .array(SemanticSnapshotBuilder.computedStyles.map(JSONValue.string))], session: session)
        async let metrics = cdp.send("Page.getLayoutMetrics", session: session)
        async let info = cdp.send("Target.getTargetInfo", ["targetId": .string(live.tab.targetID)])
        let (axTree, domSnapshot, layout, target) = try await (tree, dom, metrics, info)
        let page = SemanticSnapshotBuilder.build(ax: axTree, snapshot: domSnapshot, viewport: Self.viewport(layout), query: args.string("query").map { String($0.prefix(200)) })
        counters.snapshot += 1
        let snapshotID = "p\(counters.snapshot)"
        snapshots[Self.key(targetID, tabID)] = TabSnapshot(id: snapshotID, nodes: Dictionary(uniqueKeysWithValues: page.selected.enumerated().map { ($0.offset, $0.element.backendNodeID) }))
        let url = target["targetInfo"]?["url"]?.string ?? "", title = target["targetInfo"]?["title"]?.string ?? ""
        let actionable = page.selected.filter { !$0.actions.isEmpty }.count
        return ComputerReply.success("semantic snapshot \(snapshotID) of \(url): \(actionable) action ref(s), \(page.selected.count - actionable) content ref(s)",
                                     page.json(target: targetID, tab: tabID, snapshot: snapshotID, url: url, title: title))
    }

    // MARK: browser_click

    func browserClick(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let targetID = args.string("target_id"), let tabID = args.string("tab_id") else {
                throw ComputerRefusal("browser_tab_required", "browser_click needs target_id and tab_id from the bind reply.")
            }
            try rejectForeground(args)
            let route = args.string("input_route") ?? Self.trustedRoute
            guard route == Self.trustedRoute || route == Self.domEventRoute else {
                throw ComputerRefusal("invalid_argument", "input_route must be \"trusted\" or \"dom_event\", got \"\(route)\".")
            }
            let ref = args.string("ref")
            let point = args.double("x").flatMap { x in args.double("y").map { CGPoint(x: x, y: $0) } }
            guard (ref == nil) != (point == nil) else { throw ComputerRefusal("invalid_argument", "Pass either a ref or x and y, not both and not neither.") }
            guard route == Self.trustedRoute || ref != nil else { throw ComputerRefusal("invalid_argument", "input_route=dom_event requires a ref.") }
            let live = try await resolve(target: targetID, tab: tabID, session: request.session)
            let node = try ref.map { try backendNode(for: $0, target: targetID, tab: tabID) }
            if route == Self.domEventRoute, let node, let ref {
                try await domEventClick(live.cdp, session: live.cdpSession, node: node)
                return ComputerReply.action("dispatched synthetic DOM click on \(ref) in \(tabID); the page's effect is unverifiable. Refresh page state and verify the expected postcondition.",
                                            effect: "unverifiable", route: Self.domEventRoute,
                                            ["status": .string("ok"), "target_id": .string(targetID), "tab_id": .string(tabID), "ref": .string(ref)])
            }
            let at = try await clickPoint(live.cdp, session: live.cdpSession, node: node, point: point)
            try await trustedClick(live.cdp, session: live.cdpSession, at: at)
            return ComputerReply.action("clicked (\(Int(at.x)), \(Int(at.y))) in \(tabID) with trusted input; the page's effect is unverifiable. Refresh page state and verify the expected postcondition.",
                                        effect: "unverifiable", route: Self.trustedRoute,
                                        ["status": .string("ok"), "target_id": .string(targetID), "tab_id": .string(tabID), "ref": ref.map(JSONValue.string) ?? .null,
                                         "x": .number(at.x), "y": .number(at.y)])
        }
    }

    private func backendNode(for ref: String, target: String, tab: String) throws -> Int {
        let parts = ref.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let index = Int(parts[1]), snapshots[Self.key(target, tab)]?.id == String(parts[0]),
              let node = snapshots[Self.key(target, tab)]?.nodes[index] else {
            throw ComputerRefusal("browser_ref_stale", "ref \"\(ref)\" does not belong to the latest snapshot of this tab (a new snapshot or a navigation retires every older ref). Read the tab again.", next: "get_browser_state")
        }
        return node
    }

    private func clickPoint(_ cdp: ComputerCDP, session: String, node: Int?, point: CGPoint?) async throws -> CGPoint {
        if let point { return point }
        guard let node else { throw ComputerRefusal("invalid_argument", "A click needs a ref or a point.") }
        _ = try? await cdp.send("DOM.scrollIntoViewIfNeeded", ["backendNodeId": .int(node)], session: session)
        guard let box = try? await cdp.send("DOM.getBoxModel", ["backendNodeId": .int(node)], session: session), let center = Self.quadCenter(box) else {
            throw ComputerRefusal("browser_ref_stale", "The ref's node has no layout box: it left the DOM or is hidden. Read the tab again.", next: "get_browser_state")
        }
        return center
    }

    /// Chromium's own input path: it reaches the page without the OS, so the window stays where it is. Focus emulation makes a background tab accept it.
    private func trustedClick(_ cdp: ComputerCDP, session: String, at point: CGPoint) async throws {
        do {
            _ = try await cdp.send("Emulation.setFocusEmulationEnabled", ["enabled": .bool(true)], session: session)
        } catch {
            throw ComputerRefusal("browser_input_trust_unavailable", "The tab could not enter focus emulation for trusted input (\(error.localizedDescription)). Use input_route=\"dom_event\" with a ref for a synthetic click.")
        }
        try? await pause(Self.focusEmulationSettle)
        var failure: (any Error)?
        for type in ["mousePressed", "mouseReleased"] {
            do { _ = try await cdp.send("Input.dispatchMouseEvent", ["type": .string(type), "x": .number(point.x), "y": .number(point.y), "button": .string("left"), "clickCount": .int(1)], session: session) }
            catch { failure = error; break }
        }
        let cleanup = try? await cdp.send("Emulation.setFocusEmulationEnabled", ["enabled": .bool(false)], session: session)
        if let failure {
            throw ComputerRefusal("browser_input_trust_unavailable", "The trusted input route failed (\(failure.localizedDescription)). Use input_route=\"dom_event\" with a ref for a synthetic click.")
        }
        if cleanup == nil {
            throw ComputerRefusal("browser_input_trust_unavailable", "The trusted click was acknowledged but focus emulation could not be restored, so delivery is unknown and must not be retried automatically.", ["delivery": .string("unknown"), "retryable": .bool(false)])
        }
    }

    /// The pointer, mouse and click events a real primary click produces, on the element itself. They are untrusted, so a page that checks
    /// `isTrusted` ignores them; the reply says only that they were dispatched.
    private func domEventClick(_ cdp: ComputerCDP, session: String, node: Int) async throws {
        guard let objectID = (try? await cdp.send("DOM.resolveNode", ["backendNodeId": .int(node)], session: session))?["object"]?["objectId"]?.string else {
            throw ComputerRefusal("browser_ref_stale", "The ref's node no longer resolves in the live page. Read the tab again.", next: "get_browser_state")
        }
        _ = try? await cdp.send("DOM.scrollIntoViewIfNeeded", ["backendNodeId": .int(node)], session: session)
        let reply = try await cdp.send("Runtime.callFunctionOn", ["objectId": .string(objectID), "functionDeclaration": .string(Self.clickSequence)], session: session)
        if reply["exceptionDetails"] != nil { throw ComputerCDPError(message: "the click script threw in the page") }
    }

    static let clickSequence = """
    function() {
        const el = this, view = el.ownerDocument.defaultView;
        const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
        const root = el.getRootNode(), hit = ('elementFromPoint' in root) ? root.elementFromPoint(x, y) : null;
        const target = (hit && el.contains(hit)) ? hit : el;
        const base = { bubbles: true, cancelable: true, composed: true, view, clientX: x, clientY: y,
                       screenX: x + (view.screenX || 0), screenY: y + (view.screenY || 0), button: 0 };
        const P = (type, buttons, extra) => target.dispatchEvent(new view.PointerEvent(type, { ...base, buttons, pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1, pressure: buttons ? 0.5 : 0, ...extra }));
        const M = (type, buttons, extra) => target.dispatchEvent(new view.MouseEvent(type, { ...base, buttons, detail: 0, ...extra }));
        P('pointerover', 0); P('pointerenter', 0, { bubbles: false, cancelable: false });
        M('mouseover', 0); M('mouseenter', 0, { bubbles: false, cancelable: false });
        P('pointermove', 0); M('mousemove', 0);
        const compat = P('pointerdown', 1);
        if (compat && M('mousedown', 1, { detail: 1 })) {
            const focusable = target.closest('a[href],button,input,select,textarea,summary,[tabindex],[contenteditable=""],[contenteditable="true"]');
            if (focusable && typeof focusable.focus === 'function') focusable.focus({ preventScroll: true });
        }
        P('pointerup', 0);
        if (compat) M('mouseup', 0, { detail: 1 });
        M('click', 0, { detail: 1 });
        return true;
    }
    """

    // MARK: browser_navigate

    func browserNavigate(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let targetID = args.string("target_id"), let tabID = args.string("tab_id") else {
                throw ComputerRefusal("browser_tab_required", "browser_navigate needs target_id and tab_id from the bind reply.")
            }
            guard let url = args.string("url"), let scheme = URL(string: url)?.scheme?.lowercased(), Self.schemes.contains(scheme) else {
                throw ComputerRefusal("invalid_argument", "browser_navigate only accepts http, https or about URLs.")
            }
            let live = try await resolve(target: targetID, tab: tabID, session: request.session)
            let reply = try await live.cdp.send("Page.navigate", ["url": .string(url)], session: live.cdpSession)
            if let failure = reply["errorText"]?.string { return ComputerReply.failure("navigation failed: \(failure)") }
            // Refs die with the old document.
            snapshots[Self.key(targetID, tabID)] = nil
            return ComputerReply.success("navigated \(tabID) to \(url)", ["status": .string("ok"), "target_id": .string(targetID), "tab_id": .string(tabID), "url": .string(url), "refs_invalidated": .bool(true)])
        }
    }

    // MARK: Binding and connection

    private struct Live {
        let tab: Tab
        let cdp: ComputerCDP
        let cdpSession: String
    }

    /// A target, tab and session that still describe a live page of the browser they were bound to.
    private func resolve(target targetID: String, tab tabID: String, session: String) async throws -> Live {
        guard let binding = bindings[targetID], binding.session == session, kill(binding.browser.pid, 0) == 0,
              windows.frame(of: binding.windowID)?.pid == binding.browser.pid else {
            throw ComputerRefusal("browser_binding_stale", "target_id \"\(targetID)\" is unknown, belongs to another session, or its browser window is gone. Bind the window again with get_browser_state.", next: "get_browser_state")
        }
        guard let tab = binding.tabs[tabID] else {
            throw ComputerRefusal("browser_tab_not_found", "tab_id \"\(tabID)\" is not a tab of this binding. Bind the window again to list its tabs.", next: "get_browser_state")
        }
        let cdp = try await connection(for: binding.browser)
        return Live(tab: tab, cdp: cdp, cdpSession: try await attach(cdp, tab, binding: targetID))
    }

    private func connection(for browser: OwnedBrowser) async throws -> ComputerCDP {
        if let known = connections[browser.pid], await known.isOpen { return known }
        let fresh = try await connect(browser.endpoint)
        connections[browser.pid] = fresh
        return fresh
    }

    /// A flattened session for the tab, made once per connection; a new connection starts with none.
    private func attach(_ cdp: ComputerCDP, _ tab: Tab, binding: String) async throws -> String {
        let key = Self.key(binding, tab.id)
        if let known = attachments[key], known.connection == ObjectIdentifier(cdp) { return known.session }
        let reply = try await cdp.send("Target.attachToTarget", ["targetId": .string(tab.targetID), "flatten": .bool(true)])
        guard let session = reply["sessionId"]?.string else { throw ComputerCDPError(message: "Target.attachToTarget returned no session.") }
        attachments[key] = Attachment(connection: ObjectIdentifier(cdp), session: session)
        return session
    }

    private func isVisible(_ cdp: ComputerCDP, _ tab: Tab, binding: String) async -> Bool {
        guard let session = try? await attach(cdp, tab, binding: binding),
              let reply = try? await cdp.send("Runtime.evaluate", ["expression": .string("document.visibilityState"), "returnByValue": .bool(true)], session: session) else { return false }
        return reply["result"]?["value"]?.string == "visible"
    }

    private func pageTargets(_ cdp: ComputerCDP) async throws -> [JSONValue] {
        (try await cdp.send("Target.getTargets"))["targetInfos"]?.array?.filter { $0["type"]?.string == "page" } ?? []
    }

    private func forget(_ binding: String) {
        bindings[binding] = nil
        for key in attachments.keys where key.hasPrefix(binding + "/") { attachments[key] = nil }
        for key in snapshots.keys where key.hasPrefix(binding + "/") { snapshots[key] = nil }
    }

    // MARK: Helpers

    private static func key(_ binding: String, _ tab: String) -> String { "\(binding)/\(tab)" }

    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.minX - b.minX, a.minY - b.minY, a.width - b.width, a.height - b.height].allSatisfy { abs($0) <= frameTolerance }
    }

    static func rect(_ value: JSONValue?) -> CGRect? {
        guard let left = value?["left"]?.double, let top = value?["top"]?.double, let width = value?["width"]?.double, let height = value?["height"]?.double else { return nil }
        return CGRect(x: left, y: top, width: width, height: height)
    }

    /// The visible part of the page, in the page's own coordinates, which is where the DOM snapshot puts every box.
    static func viewport(_ metrics: JSONValue) -> CGRect? {
        guard let view = metrics["cssVisualViewport"] ?? metrics["visualViewport"], let x = view["pageX"]?.double, let y = view["pageY"]?.double,
              let width = view["clientWidth"]?.double, let height = view["clientHeight"]?.double else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Center of the content quad of a `DOM.getBoxModel` reply.
    static func quadCenter(_ box: JSONValue) -> CGPoint? {
        let numbers = (box["model"]?["content"]?.array ?? []).compactMap(\.double)
        guard numbers.count >= 8 else { return nil }
        return CGPoint(x: (numbers[0] + numbers[2] + numbers[4] + numbers[6]) / 4, y: (numbers[1] + numbers[3] + numbers[5] + numbers[7]) / 4)
    }

    private func rejectForeground(_ args: ComputerArguments) throws {
        guard args.string("delivery_mode") == "foreground" else { return }
        throw ComputerRefusal("foreground_unavailable", "Rick's browser control never brings the browser forward. DevTools input reaches the page in the background, so a foreground delivery is not needed or available.")
    }

    private func attempt(_ body: () async throws -> JSONValue) async throws -> JSONValue {
        do { return try await body() }
        catch let refusal as ComputerRefusal { return refusal.reply }
        catch let error as ComputerCDPError { return ComputerReply.failure("The browser call failed: \(error.message)") }
    }
}
