import AppKit
import ApplicationServices
import Foundation
import os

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
}

/// Reads another app's accessibility tree, asking Chromium and Electron apps to build theirs first.
struct SystemComputerBackend {
    init() {
        // The timeout is per element object, so the process-wide default is the only way to bound every
        // call a walk makes. Without it a hung app stalls a call for six seconds; a slow Electron tree needs the driver's 2 s.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), AXComputerElement.messagingTimeout)
    }

    private static let probed = OSAllocatedUnfairLock(initialState: [pid_t: WebEnablement.Stamp]())

    /// Chromium and Electron build their accessibility tree only after being asked. Once per process.
    func root(pid: pid_t) -> any UIElementRef {
        let app = AXUIElementCreateApplication(pid)
        let stamp = WebEnablement.startStamp(pid: pid)
        if Self.trusted(), Self.probed.withLock({ Self.claim(pid, stamp, in: &$0) }), Self.isChromium(pid: pid) { Self.ask(app) }
        return AXElement(element: app)
    }

    /// True the first time a process is seen. The start time tells a reused pid from the process already probed; a process with no readable start time is gone.
    static func claim(_ pid: pid_t, _ stamp: WebEnablement.Stamp?, in probed: inout [pid_t: WebEnablement.Stamp]) -> Bool {
        guard let stamp, probed[pid] != stamp else { return false }
        probed[pid] = stamp
        return true
    }

    /// Without the Accessibility grant every ask fails, so nothing learned then may outlive it: the first trusted look asks afresh.
    private static func trusted() -> Bool {
        guard AXIsProcessTrusted() else {
            probed.withLock { $0.removeAll() }
            return false
        }
        return true
    }

    private static func ask(_ app: AXUIElement) {
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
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
