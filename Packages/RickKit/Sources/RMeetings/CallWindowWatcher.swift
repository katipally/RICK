import AppKit
import ApplicationServices
import Foundation
import Synchronization

/// Keeps one accessibility observer on each running call app or browser (nothing on any other app) and answers which of them show a call window now.
/// Observers are added when an app launches or is first seen in front, and dropped when it quits. Without the Accessibility grant nothing attaches and `calls()` is empty;
/// the grant arriving is noticed through the system's accessibility notification. Notifications only wake `onChange`; the windows are read on demand.
final class CallWindowWatcher: @unchecked Sendable {
    private struct Attached: @unchecked Sendable {
        let app: MeetingApps.App
        let element: AXUIElement
        let observer: AXObserver
    }

    private struct Running: @unchecked Sendable {
        var attached: [pid_t: Attached] = [:]
        var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
        var onChange: @Sendable () -> Void = {}
    }

    private let state = Mutex<Running?>(nil)

    func start(onChange: @escaping @Sendable () -> Void) {
        let began = state.withLock { state -> Bool in
            guard state == nil else { return false }
            state = Running(onChange: onChange)
            return true
        }
        guard began else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @Sendable (NSRunningApplication?) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { note in handler(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication) }
            state.withLock { $0?.tokens.append((center, token)) }
        }
        observe(workspace, NSWorkspace.didLaunchApplicationNotification) { [weak self] app in if let app { self?.attach(app) } }
        observe(workspace, NSWorkspace.didActivateApplicationNotification) { [weak self] app in
            if let app { self?.attach(app) }
            self?.changed()
        }
        observe(workspace, NSWorkspace.didTerminateApplicationNotification) { [weak self] app in
            if let app { self?.detach(app.processIdentifier) }
            self?.changed()
        }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.accessibility.api")) { [weak self] _ in
            self?.attachAll()
        }
        attachAll()
    }

    func stop() {
        guard let running = state.withLock({ let was = $0; $0 = nil; return was }) else { return }
        running.tokens.forEach { $0.center.removeObserver($0.token) }
        running.attached.values.forEach { Self.remove($0.observer) }
    }

    /// The call apps with a window that shows a call now. O(windows of the attached apps), once per wake.
    func calls() -> [MeetingApps.App] {
        let attached = state.withLock { $0.map { Array($0.attached.values) } ?? [] }
        return attached.filter { entry in
            (Self.value(entry.element, kAXWindowsAttribute) as? [AXUIElement] ?? []).contains { window in
                entry.app.window.matches(title: Self.value(window, kAXTitleAttribute) as? String ?? "", address: { Self.address(of: window) })
            }
        }.map(\.app)
    }

    private func changed() {
        let notify = state.withLock { $0?.onChange }
        notify?()
    }

    private func attachAll() {
        NSWorkspace.shared.runningApplications.forEach(attach)
        changed()
    }

    private func attach(_ running: NSRunningApplication) {
        guard let id = running.bundleIdentifier, let app = MeetingApps.byID[id], app.window != .none, !running.isTerminated, AXIsProcessTrusted() else { return }
        let pid = running.processIdentifier
        guard state.withLock({ $0 != nil && $0?.attached[pid] == nil }) else { return }
        var created: AXObserver?
        guard AXObserverCreate(pid, Self.callback, &created) == .success, let observer = created else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // An app still starting refuses with cannotComplete; it is tried again when it comes to the front.
        let added = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification].map { AXObserverAddNotification(observer, element, $0 as CFString, refcon) }
        guard added.allSatisfy({ $0 == .success }) else { return }
        for window in Self.value(element, kAXWindowsAttribute) as? [AXUIElement] ?? [] { watch(window, observer) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        let kept = state.withLock { state -> Bool in
            guard state != nil, state?.attached[pid] == nil else { return false }
            state?.attached[pid] = Attached(app: app, element: element, observer: observer)
            return true
        }
        if kept { changed() } else { Self.remove(observer) }
    }

    private func detach(_ pid: pid_t) {
        state.withLock { $0?.attached.removeValue(forKey: pid) }.map { Self.remove($0.observer) }
    }

    /// Titles change and windows close on the window itself, not on the app.
    private func watch(_ window: AXUIElement, _ observer: AXObserver) {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXTitleChangedNotification, kAXUIElementDestroyedNotification] { AXObserverAddNotification(observer, window, name as CFString, refcon) }
    }

    private static let callback: AXObserverCallback = { observer, element, name, refcon in
        guard let refcon else { return }
        let watcher = Unmanaged<CallWindowWatcher>.fromOpaque(refcon).takeUnretainedValue()
        let name = name as String
        if name == kAXWindowCreatedNotification || name == kAXFocusedWindowChangedNotification { watcher.watch(element, observer) }
        watcher.changed()
    }

    private static func remove(_ observer: AXObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    /// Safari and several others publish the page address on the window; the rest on the web area, which is not searched for here, so their title rule applies.
    private static func address(of window: AXUIElement) -> URL? {
        (value(window, kAXDocumentAttribute) as? String).flatMap { URL(string: $0) }
    }
}
