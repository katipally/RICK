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
        return AXElement(element: child, timeout: timeout)
    }

    func related(_ attribute: String) -> (any UIElementRef)? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return adopt(unsafeDowncast(value, to: AXUIElement.self))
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

    /// Chromium and Electron build their accessibility tree only after being asked. Once per process.
    func root(pid: pid_t) -> any UIElementRef {
        let app = AXUIElementCreateApplication(pid)
        if Self.probed.withLock({ $0.insert(pid).inserted }), Self.isChromium(pid: pid) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return AXElement(element: app)
    }

    func focused(pid: pid_t) -> (any UIElementRef)? { root(pid: pid).related(kAXFocusedUIElementAttribute) }

    /// O(frameworks in the bundle), a handful of stat calls.
    private static func isChromium(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleURL else { return false }
        let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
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
