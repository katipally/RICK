import ApplicationServices
import Foundation

/// Tells when the focused window of one app changes or is retitled, which is how a browser tab switch shows up.
@MainActor
final class WindowObserver {
    /// Carried through the C callback as its refcon.
    final class Box: Sendable {
        let call: @Sendable () -> Void
        init(_ call: @escaping @Sendable () -> Void) { self.call = call }
    }

    private static let callback: AXObserverCallback = { _, _, _, refcon in
        guard let refcon else { return }
        Unmanaged<Box>.fromOpaque(refcon).takeUnretainedValue().call()
    }

    /// Seconds a stuck app may block the main thread per accessibility call.
    private static let axTimeout: Float = 0.5

    private let emit: @Sendable (CaptureTrigger) -> Void
    private var box: Box?
    private var observer: AXObserver?
    private var app: AXUIElement?
    private var window: AXUIElement?

    init(emit: @escaping @Sendable (CaptureTrigger) -> Void) { self.emit = emit }

    /// Follows the app with `pid`, or nothing for nil. A refused observer (no Accessibility grant, a gone app) leaves the other triggers to cover.
    func watch(pid: pid_t?) {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        (observer, app, window, box) = (nil, nil, nil, nil)
        var created: AXObserver?
        guard let pid, AXIsProcessTrusted(), AXObserverCreate(pid, Self.callback, &created) == .success, let created else { return }
        let box = Box { [weak self] in MainActor.assumeIsolated { self?.changed() } }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, Self.axTimeout)
        AXObserverAddNotification(created, element, kAXFocusedWindowChangedNotification as CFString, Unmanaged.passUnretained(box).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        (observer, app, self.box) = (created, element, box)
        watchTitle()
    }

    private func changed() {
        watchTitle()
        emit(.window)
    }

    /// Title changes are announced by the window, not the app, so the subscription follows the focused window.
    private func watchTitle() {
        guard let observer, let app, let box else { return }
        if let window { AXObserverRemoveNotification(observer, window, kAXTitleChangedNotification as CFString) }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { window = nil; return }
        let focused = value as! AXUIElement
        AXUIElementSetMessagingTimeout(focused, Self.axTimeout)
        AXObserverAddNotification(observer, focused, kAXTitleChangedNotification as CFString, Unmanaged.passUnretained(box).toOpaque())
        window = focused
    }
}
