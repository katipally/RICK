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
    /// Launches the app if needed and brings it forward.
    func open(bundleID: String) async throws -> RunningApp
    func send(key: DesktopKey, to pid: pid_t) throws
    func type(_ text: String, to pid: pid_t) throws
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

    func string(_ attribute: String) -> String? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value as? String : nil
    }

    func actions() -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success ? (names as? [String] ?? []) : []
    }

    func perform(_ action: String) -> Bool { AXUIElementPerformAction(element, action as CFString) == .success }

    func set(_ attribute: String, _ value: UIValue) -> Bool {
        let object: CFTypeRef = switch value {
        case .text(let text): text as CFString
        case .flag(let flag): flag as CFBoolean
        case .number(let number): number as CFNumber
        }
        return AXUIElementSetAttributeValue(element, attribute as CFString, object) == .success
    }

    func number(_ attribute: String) -> Double? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.doubleValue
    }

    func related(_ attribute: String) -> (any UIElementRef)? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return adopt(unsafeDowncast(value, to: AXUIElement.self))
    }

    func isSame(as other: any UIElementRef) -> Bool {
        guard let other = other as? AXElement else { return false }
        return CFEqual(element, other.element)
    }

    func selectedText() -> String? {
        let before = node()
        guard !before.role.isEmpty, !before.isSecure,
              !ComputerSafety.isPasswordLike(before) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) == .success,
              let text = value as? String, !text.isEmpty, text.count <= 4000 else { return nil }
        let after = node()
        guard after.role == before.role, !after.isSecure,
              !ComputerSafety.isPasswordLike(after) else { return nil }
        return text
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
        if Self.probed.withLock({ $0.insert(pid).inserted }), AppTraits.of(pid: pid, windowCount: 1).isChromium {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return AXElement(element: app)
    }

    func focused(pid: pid_t) -> (any UIElementRef)? { root(pid: pid).related(kAXFocusedUIElementAttribute) }

    func open(bundleID: String) async throws -> RunningApp {
        guard bundleID != Bundle.main.bundleIdentifier else { throw ChatError.invalidRequest("Rick cannot control itself.") }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) {
            running.unhide()
            running.activate()
        } else {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                throw ChatError.invalidRequest("No installed app has bundle ID \(bundleID). Use apps for running apps.")
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        // Launch is asynchronous: wait for the app to finish starting and show a window.
        for _ in 0..<30 {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, app.isFinishedLaunching {
                let ready = app.isActive || AXElement(element: AXUIElementCreateApplication(app.processIdentifier)).related(kAXFocusedWindowAttribute) != nil
                if ready { break }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let app = apps().first(where: { $0.bundleID == bundleID }) else { throw ChatError.invalidRequest("The app did not start.") }
        return app
    }

    func send(key: DesktopKey, to pid: pid_t) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: false) else {
            throw ChatError.invalidRequest("Could not create key input.")
        }
        down.flags = key.flags; up.flags = key.flags
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: MacDesktopDriver.eventTag)
            event.postToPid(pid)
        }
    }

    func type(_ text: String, to pid: pid_t) throws {
        // Unicode events keep the clipboard untouched; one event pair per Character keeps emoji whole.
        for character in text {
            guard let (down, up) = DesktopKey.unicodeEvents(character) else { throw ChatError.invalidRequest("Could not create keyboard input.") }
            for event in [down, up] {
                event.setIntegerValueField(.eventSourceUserData, value: MacDesktopDriver.eventTag)
                event.postToPid(pid)
            }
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
