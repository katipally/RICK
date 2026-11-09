import AppKit
import ApplicationServices
import Foundation
import os

struct RunningApp: Sendable, Equatable {
    let name: String
    let bundleID: String
    let pid: pid_t
    var frontmost = false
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
    /// Keeps a value whole. Computer use clips each to 400 characters so one text view cannot flood a tool result.
    var fullText = false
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
        if !fullText { node.value = String(node.value.prefix(400)) }
        if let origin = Self.point(list[8]), let size = Self.size(list[9]) { node.frame = CGRect(origin: origin, size: size) }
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
        return AXElement(element: child, timeout: timeout, fullText: fullText)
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
    func chain(at point: CGPoint, depth: Int = 3) -> [UINode] {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &hit) == .success, let hit else { return [] }
        var current: AXElement? = adopt(hit)
        var nodes: [UINode] = []
        for _ in 0...depth {
            guard let here = current else { break }
            nodes.append(here.node())
            current = here.related(kAXParentAttribute) as? AXElement
        }
        return nodes
    }
}

struct SystemComputerBackend: ComputerBackend {
    init() {
        // The timeout is per element object, so the process-wide default is the only way to bound every
        // call a walk makes. Without it a hung app stalls a call for six seconds.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    var permissions: ComputerPermissions { .current }

    func apps() -> [RunningApp] {
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own && $0.bundleIdentifier != nil }
            .map { RunningApp(name: $0.localizedName ?? $0.bundleIdentifier ?? "App", bundleID: $0.bundleIdentifier ?? "",
                              pid: $0.processIdentifier, frontmost: $0.processIdentifier == front) }
            .sorted { $0.frontmost && !$1.frontmost }
    }

    private static let probed = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    private struct Awake { var seen = Set<pid_t>(), tries: [pid_t: Int] = [:], enhanced = Set<pid_t>() }
    private static let awake = OSAllocatedUnfairLock(initialState: Awake())

    /// Chromium and Electron build their accessibility tree only after being asked. Once per process; `awaken` asks again and waits.
    func root(pid: pid_t) -> any UIElementRef {
        let app = AXUIElementCreateApplication(pid)
        if Self.probed.withLock({ $0.insert(pid).inserted }), Self.isChromium(pid: pid) { Self.ask(app, pid: pid) }
        return AXElement(element: app)
    }

    /// Chrome ignores AXManualAccessibility, which Electron honours, and builds its tree for AXEnhancedUserInterface instead. That one makes some window
    /// managers misplace windows, so Electron never gets it and `releaseWake` turns it off again when the turn ends.
    private static func ask(_ app: AXUIElement, pid: pid_t) {
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard !isElectron(pid: pid), awake.withLock({ $0.enhanced.insert(pid).inserted }) else { return }
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    /// Asks a Chromium or Electron app for its page tree and waits up to `seconds` for a web area to show in it. Free once one was seen; after one full
    /// wait that found nothing, later calls wait a fraction of it, so a page with no web area costs the wait once. O(nodes walked) per poll, at most 600.
    func awaken(pid: pid_t, waiting seconds: Double) -> Bool {
        guard !Self.awake.withLock({ $0.seen.contains(pid) }) else { return true }
        let app = AXUIElementCreateApplication(pid)
        Self.ask(app, pid: pid)
        let tries = Self.awake.withLock { state -> Int in defer { state.tries[pid, default: 0] += 1 }; return state.tries[pid, default: 0] }
        let deadline = ContinuousClock.now + .milliseconds(Int((tries == 0 ? seconds : seconds / 6) * 1000))
        repeat {
            var budget = WalkBudget(seconds: 0.5, maxNodes: 600)
            if Self.hasWebArea(AXElement(element: app), budget: &budget) {
                Self.awake.withLock { _ = $0.seen.insert(pid) }
                return true
            }
            Thread.sleep(forTimeInterval: 0.2)
        } while ContinuousClock.now < deadline
        return false
    }

    private static func hasWebArea(_ element: AXElement, budget: inout WalkBudget) -> Bool {
        guard budget.spend() else { return false }
        if element.node().role == "AXWebArea" { return true }
        for child in element.children() {
            if let child = child as? AXElement, hasWebArea(child, budget: &budget) { return true }
        }
        return false
    }

    /// Turns AXEnhancedUserInterface back off in the apps this process turned it on in. Their page trees go away until they are asked again.
    static func releaseWake() {
        let pids = awake.withLock { state -> Set<pid_t> in defer { state = Awake() }; return state.enhanced }
        for pid in pids { AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
    }

    /// The application element with no per-value clip, for readers that want a window's whole text.
    func fullTextRoot(pid: pid_t) -> any UIElementRef {
        guard var app = root(pid: pid) as? AXElement else { return root(pid: pid) }
        app.fullText = true
        return app
    }

    func focused(pid: pid_t) -> (any UIElementRef)? { root(pid: pid).related(kAXFocusedUIElementAttribute) }

    private static func frameworks(of pid: pid_t) -> [String]? {
        guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleURL else { return nil }
        return (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
    }

    static func isElectron(pid: pid_t) -> Bool { frameworks(of: pid)?.contains("Electron Framework.framework") == true }

    /// O(frameworks in the bundle), a handful of stat calls.
    static func isChromium(pid: pid_t) -> Bool {
        guard let frameworks = frameworks(of: pid), let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return false }
        return frameworks.contains("Electron Framework.framework") || frameworks.contains { name in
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
