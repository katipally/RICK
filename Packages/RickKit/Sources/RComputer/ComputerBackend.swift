import AppKit
import ApplicationServices
import Foundation
import os

struct RunningApp: Sendable, Equatable {
    let name: String
    let bundleID: String
    let pid: pid_t
    var frontmost = false
    /// Empty for an ordinary Dock app; see `AppKind`.
    var kind = ""
}

/// What sort of app a running process is, judged by activation policy and what it shows, never by a name list.
enum AppKind {
    static let menubar = "menubar", background = "background"

    /// Nil when the app offers nothing to drive. Accessory apps (status-item apps, launcher utilities) count once they own a window or a status item; a
    /// prohibited one only while it owns a visible window.
    static func classify(policy: NSApplication.ActivationPolicy, hasWindow: Bool, hasStatusItem: Bool) -> String? {
        switch policy {
        case .regular: ""
        case .accessory: hasWindow || hasStatusItem ? menubar : nil
        default: hasWindow ? background : nil
        }
    }
}

/// Everything computer use needs from the machine. Tests supply a fake tree and recorded input.
protocol ComputerBackend: Sendable {
    var permissions: ComputerPermissions { get }
    func apps() -> [RunningApp]
    func root(pid: pid_t) -> any UIElementRef
    func focused(pid: pid_t) -> (any UIElementRef)?
}

/// AXUIElement is thread-safe to call and reference-counted; it only lacks a Sendable annotation.
struct AXElement: UIElementRef, @unchecked Sendable {
    let element: AXUIElement
    /// Seconds one call may wait on a stuck app, passed on to the elements this one returns. Zero keeps the process default.
    var timeout: Float = 0
    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute,
        kAXDescriptionAttribute, kAXIdentifierAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXPlaceholderValueAttribute]

    func node() -> UINode {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, [], &values) == .success,
              let list = values as? [AnyObject], list.count == Self.attributes.count else { return UINode() }
        // Failed attributes come back as AXValue errors, which are neither strings nor numbers.
        func text(_ index: Int) -> String {
            if let string = list[index] as? String { return string }
            if CFGetTypeID(list[index]) == CFNumberGetTypeID(), let number = list[index] as? NSNumber { return number.stringValue }
            return ""
        }
        var node = UINode(role: text(0), subrole: text(1), title: text(2), value: text(3), desc: text(4), identifier: text(5),
                          enabled: (list[6] as? Bool) ?? true, focused: (list[7] as? Bool) ?? false)
        node.placeholder = text(10)
        if node.isSecure { node.value = "" }
        node.value = String(node.value.prefix(400))
        if let origin = Self.point(list[8]), let size = Self.size(list[9]) {
            let frame = CGRect(origin: origin, size: size)
            if BoardGeometry.isFinite(frame) { node.frame = frame }
        }
        return node
    }

    private static func point(_ object: AnyObject) -> CGPoint? {
        var value = CGPoint.zero
        return CFGetTypeID(object) == AXValueGetTypeID() && AXValueGetValue(unsafeDowncast(object, to: AXValue.self), .cgPoint, &value) ? value : nil
    }

    private static func size(_ object: AnyObject) -> CGSize? {
        var value = CGSize.zero
        return CFGetTypeID(object) == AXValueGetTypeID() && AXValueGetValue(unsafeDowncast(object, to: AXValue.self), .cgSize, &value) ? value : nil
    }

    func children() -> [any UIElementRef] {
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, 200, &result) == .success,
              let list = result as? [AXUIElement] else { return [] }
        return list.map(adopt)
    }

    private func adopt(_ child: AXUIElement) -> AXElement {
        if timeout > 0 { AXUIElementSetMessagingTimeout(child, timeout) }
        return AXElement(element: child, timeout: timeout)
    }

    func related(_ attribute: String) -> (any UIElementRef)? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return adopt(unsafeDowncast(value, to: AXUIElement.self))
    }

    func attribute(_ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
        return (value as? String) ?? (value as? NSURL)?.absoluteString
    }

    /// The element this application element finds at a screen point, then its parents up to `depth`, innermost first. O(depth) calls, however large the tree.
    func chain(at point: CGPoint, depth: Int = 3) -> [AXElement] {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &hit) == .success, let hit else { return [] }
        var current: AXElement? = adopt(hit)
        var elements: [AXElement] = []
        for _ in 0...depth {
            guard let here = current else { break }
            elements.append(here)
            current = here.related(kAXParentAttribute) as? AXElement
        }
        return elements
    }

    /// What this element says about taking typed text. `focused` is whether it is the focus, the only element whose caret means anything. O(1) calls.
    func claim(role: String, focused: Bool) -> FieldClaim {
        func settable(_ name: String) -> Bool {
            var yes = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, name as CFString, &yes) == .success && yes.boolValue
        }
        var editable: CFTypeRef?, range: CFTypeRef?
        return FieldClaim(role: role,
                          editable: AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editable) == .success && (editable as? Bool) == true,
                          settableValue: settable(kAXValueAttribute), settableSelection: settable(kAXSelectedTextRangeAttribute),
                          caret: focused && AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success)
    }
}

struct SystemComputerBackend: ComputerBackend {
    init() {
        // The timeout is per element object, so the process-wide default is the only way to bound every
        // call a walk makes. Without it a hung app stalls a call for six seconds; a slow Electron tree needs the driver's 2 s.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), AXComputerElement.messagingTimeout)
    }

    var permissions: ComputerPermissions { .current }

    /// O(running apps) plus one window-list read and one accessibility read per accessory app.
    func apps() -> [RunningApp] {
        let own = ProcessInfo.processInfo.processIdentifier
        let front = ScreenContextMonitor.frontPID
        let windowed = Set(WindowCatalog.all(onScreenOnly: true).filter { $0.layer == 0 && $0.bounds.width > 40 && $0.bounds.height > 40 }.map(\.pid))
        return NSWorkspace.shared.runningApplications.compactMap { app -> RunningApp? in
            let pid = app.processIdentifier
            guard pid != own, let id = app.bundleIdentifier,
                  let kind = AppKind.classify(policy: app.activationPolicy, hasWindow: windowed.contains(pid),
                                              hasStatusItem: app.activationPolicy == .accessory && Self.hasStatusItem(pid: pid)) else { return nil }
            return RunningApp(name: app.localizedName ?? id, bundleID: id, pid: pid, frontmost: pid == front, kind: kind)
        }.sorted { $0.frontmost && !$1.frontmost }
    }

    private static let statusItems = OSAllocatedUnfairLock(initialState: [pid_t: (found: Bool, at: ContinuousClock.Instant)]())
    /// `apps()` runs several times per action, and an unresponsive accessory app answers only after the messaging timeout, so each answer is kept for `statusItemTTL` (a timeout counts as none)
    /// and asked with a short timeout of its own. Long enough to catch an item an app adds after launch on a later action. O(1) per app once cached.
    private static let statusItemTTL = Duration.seconds(30)
    private static let statusItemTimeout: Float = 0.25

    private static func hasStatusItem(pid: pid_t) -> Bool {
        let now = ContinuousClock.now
        if let known = statusItems.withLock({ $0[pid] }), now - known.at < statusItemTTL { return known.found }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, statusItemTimeout)
        var bar: CFTypeRef?
        let found = AXUIElementCopyAttributeValue(app, "AXExtrasMenuBar" as CFString, &bar) == .success && bar != nil
        statusItems.withLock { $0[pid] = (found, now) }
        return found
    }

    private static let probed = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    private struct Awake { var cache: [pid_t: WebEnablement] = [:], enhanced = Set<pid_t>() }
    private static let awake = OSAllocatedUnfairLock(initialState: Awake())

    /// Seconds one wait for the page's web area may take, the settle once it appears, and the gaps between polls.
    static let webAreaTimeout = 4.0
    static let webAreaPoll = 0.1
    static let settleMax = 0.5
    static let settlePoll = 0.05
    /// Nodes of a web area counted to tell its subtree has stopped growing.
    static let settleSample = 128

    /// Chromium and Electron build their accessibility tree only after being asked. Once per process; `awaken` asks again and waits.
    func root(pid: pid_t) -> any UIElementRef {
        let app = AXUIElementCreateApplication(pid)
        if Self.trusted(), Self.probed.withLock({ $0.insert(pid).inserted }), Self.isChromium(pid: pid) { Self.ask(app, pid: pid) }
        return AXElement(element: app)
    }

    /// Without the Accessibility grant every ask fails, so nothing learned then may outlive it: the wake state is dropped and the first trusted look asks afresh.
    private static func trusted() -> Bool {
        guard AXIsProcessTrusted() else {
            probed.withLock { $0 = [] }
            awake.withLock { $0.cache = [:] }
            return false
        }
        return true
    }

    /// Forgets that `pid` was asked, so the next `awaken` asks and waits again. For a read that found the page empty although the app was thought awake.
    static func forgetWake(pid: pid_t) {
        probed.withLock { _ = $0.remove(pid) }
        awake.withLock { $0.cache[pid] = nil }
    }

    /// AXManualAccessibility is the opt-in with no side effects. AXEnhancedUserInterface makes some window managers move and resize windows, so it is tried only when
    /// `enhanced` is allowed (the page still has no tree after the first ask) and the app reports the first unsupported; `releaseWake` turns it off when the turn ends.
    /// The page stays pinned visible while it is driven.
    private static func ask(_ app: AXUIElement, pid: pid_t, enhanced: Bool = false) {
        OcclusionKeepAlive.shared.keepVisible(pid: pid)
        guard AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .attributeUnsupported, enhanced,
              awake.withLock({ $0.enhanced.insert(pid).inserted }) else { return }
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    /// Asks a Chromium or Electron app for its page tree and waits up to `seconds` for a web area to show in it and stop growing. Free once one was seen for
    /// this process lifetime; a wait that found nothing is retried after a backoff, at most `WebEnablement.maxAttempts` times. O(nodes walked) per poll, at most 600.
    func awaken(pid: pid_t, waiting seconds: Double = SystemComputerBackend.webAreaTimeout) -> Bool {
        guard Self.trusted() else { return false }
        let stamp = WebEnablement.startStamp(pid: pid)
        switch Self.awake.withLock({ WebEnablement.next(cached: $0.cache[pid], observed: stamp, now: .now) }) {
        case .skip(let complete): return complete
        case .run(let prior):
            let app = AXUIElementCreateApplication(pid)
            Self.ask(app, pid: pid)
            let found = Self.waitForWebArea(app, pid: pid, seconds: seconds)
            if let stamp {
                Self.awake.withLock { $0.cache[pid] = WebEnablement(stamp: stamp, wait: found ? .complete : .timedOut(attempts: prior + 1, at: .now)) }
            }
            return found
        }
    }

    private static func waitForWebArea(_ app: AXUIElement, pid: pid_t, seconds: Double) -> Bool {
        let start = ContinuousClock.now, deadline = start + .milliseconds(Int(seconds * 1000))
        var reasserted = false
        repeat {
            if var size = webAreaSize(app) {
                for _ in 0..<Int(settleMax / settlePoll) {
                    Thread.sleep(forTimeInterval: settlePoll)
                    guard let now = webAreaSize(app) else { break }
                    if now > 0, now == size { break }
                    size = now
                }
                return true
            }
            if !reasserted, ContinuousClock.now - start >= (deadline - start) / 2 { reasserted = true; ask(app, pid: pid, enhanced: true) }
            Thread.sleep(forTimeInterval: webAreaPoll)
        } while ContinuousClock.now < deadline
        return false
    }

    /// Nodes under the first web area, counted up to `settleSample`; nil when the tree has none.
    private static func webAreaSize(_ app: AXUIElement) -> Int? {
        var budget = WalkBudget(seconds: 0.5, maxNodes: 600)
        guard let area = firstWebArea(AXElement(element: app), budget: &budget) else { return nil }
        var count = WalkBudget(seconds: 0.5, maxNodes: settleSample)
        ElementSearch.walk(area, budget: &count) { _, _, _ in }
        return count.visited
    }

    private static func firstWebArea(_ element: AXElement, budget: inout WalkBudget) -> AXElement? {
        guard budget.spend() else { return nil }
        if element.node().role == "AXWebArea" { return element }
        for child in element.children() {
            if let child = child as? AXElement, let found = firstWebArea(child, budget: &budget) { return found }
        }
        return nil
    }

    /// Turns AXEnhancedUserInterface back off in the apps this process turned it on in, and lets the pinned windows report occlusion again.
    /// Their page trees go away until they are asked again.
    static func releaseWake() {
        let pids = awake.withLock { state -> Set<pid_t> in
            defer { state.enhanced.forEach { state.cache[$0] = nil }; state.enhanced = [] }
            return state.enhanced
        }
        for pid in pids { AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        OcclusionKeepAlive.shared.releaseAll()
    }

    func focused(pid: pid_t) -> (any UIElementRef)? { root(pid: pid).related(kAXFocusedUIElementAttribute) }

    private static func frameworks(of pid: pid_t) -> [String]? {
        guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleURL else { return nil }
        return (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
    }

    /// Chromium-derived engines (Chrome, Electron, CEF hosts) build their web tree lazily; a WebKit host exposes its web area at once. Judged by the frameworks
    /// the bundle ships, not a bundle-id list.
    static func hasLazyWebAccessibility(frameworks: [String]) -> Bool {
        frameworks.contains { name in ["chrom", "electron", "cef"].contains { name.lowercased().contains($0) } }
    }

    private static let chromiumKnown = OSAllocatedUnfairLock(initialState: [pid_t: (stamp: WebEnablement.Stamp?, chromium: Bool)]())

    /// Chromium and Electron alike. Kept per process, since the answer lists a directory and every act asks; the start time tells a reused pid from the process judged.
    /// O(frameworks in the bundle), a handful of stat calls, once per process.
    static func isChromium(pid: pid_t) -> Bool {
        let stamp = WebEnablement.startStamp(pid: pid)
        if let known = chromiumKnown.withLock({ $0[pid] }), stamp != nil, known.stamp == stamp { return known.chromium }
        guard let answer = judgeChromium(pid: pid) else { return false }
        if stamp != nil { chromiumKnown.withLock { $0[pid] = (stamp, answer) } }
        return answer
    }

    /// Nil when the app's bundle cannot be read, which is not an answer to keep.
    private static func judgeChromium(pid: pid_t) -> Bool? {
        guard let frameworks = frameworks(of: pid), let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return nil }
        return hasLazyWebAccessibility(frameworks: frameworks) || frameworks.contains { name in
            name.hasSuffix(".framework") && FileManager.default.fileExists(
                atPath: bundle.appendingPathComponent("Contents/Frameworks/\(name)/Versions/Current/Resources/chrome_100_percent.pak").path)
        }
    }
}

/// Counts bodies still running after their caller gave up. Each holds a thread, so `limit` is the most
/// threads a hung app can pin.
final class BoundedPool: Sendable {
    static let shared = BoundedPool(limit: 8)
    let limit: Int
    private let stragglers = OSAllocatedUnfairLock(initialState: 0)
    init(limit: Int) { self.limit = limit }
    var hasRoom: Bool { stragglers.withLock { $0 < limit } }
    func add() { stragglers.withLock { $0 += 1 } }
    func remove() { stragglers.withLock { $0 -= 1 } }
}

private struct BoundedState<T: Sendable>: Sendable {
    var finished = false
    var started = false
    var bodyDone = false
    var continuation: CheckedContinuation<T?, Never>?
}

/// Runs blocking work off the caller and gives up after `seconds`, or at once when the task is cancelled. A
/// call stuck inside another app's process cannot be cancelled, so the caller is released and the straggler
/// finishes on its own. Once `pool.limit` stragglers are stuck, calls return nil immediately instead of
/// starting another thread.
func bounded<T: Sendable>(_ seconds: Double, pool: BoundedPool = .shared, _ body: @escaping @Sendable () -> T) async throws -> T? {
    try Task.checkCancellation()
    guard pool.hasRoom else { return nil }
    let slot = OSAllocatedUnfairLock(initialState: BoundedState<T>())
    @Sendable func finish(_ value: T?) {
        let waiting = slot.withLock { state -> CheckedContinuation<T?, Never>? in
            guard !state.finished else { return nil }
            state.finished = true
            if state.started && !state.bodyDone { pool.add() }
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(returning: value)
    }
    let value = await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let cancelledEarly = slot.withLock { state -> Bool in
                if state.finished { return true }
                state.continuation = continuation
                state.started = true
                return false
            }
            if cancelledEarly { continuation.resume(returning: nil); return }
            // Own threads, not the shared pool: stuck bodies must never starve the timer that releases their caller.
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                let result = body()
                done.signal()
                let waiting = slot.withLock { state -> CheckedContinuation<T?, Never>? in
                    state.bodyDone = true
                    if state.finished { pool.remove(); return nil }
                    state.finished = true
                    defer { state.continuation = nil }
                    return state.continuation
                }
                waiting?.resume(returning: result)
            }
            Thread.detachNewThread { if done.wait(timeout: .now() + seconds) == .timedOut { finish(nil) } }
        }
    } onCancel: { finish(nil) }
    try Task.checkCancellation()
    return value
}
