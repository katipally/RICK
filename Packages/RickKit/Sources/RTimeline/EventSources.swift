import AppKit
import ApplicationServices
import Foundation

/// The OS events that ask for a capture. Key events yield a kind only: no characters and no key codes are read.
/// Without the Input Monitoring grant the typing trigger never fires, and the probe and idle fallback cover it.
@MainActor
final class EventSources {
    private let emit: @Sendable (CaptureTrigger) -> Void
    private let finish: @Sendable () -> Void
    private let windows: WindowObserver
    private var monitor: Any?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    static func start() -> (events: AsyncStream<CaptureTrigger>, sources: EventSources) {
        let (events, continuation) = AsyncStream.makeStream(of: CaptureTrigger.self, bufferingPolicy: .bufferingNewest(32))
        return (events, EventSources(emit: { continuation.yield($0) }, finish: { continuation.finish() }))
    }

    private init(emit: @escaping @Sendable (CaptureTrigger) -> Void, finish: @escaping @Sendable () -> Void) {
        self.emit = emit
        self.finish = finish
        windows = WindowObserver(emit: emit)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel], handler: Self.handler(emit))
        watch(NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification) { sources, pid in
            sources.windows.watch(pid: pid)
            FrontApp.set(pid.flatMap(NSRunningApplication.init(processIdentifier:)).map(AppRef.init))
            sources.emit(.app)
        }
        watch(.default, NSApplication.didChangeScreenParametersNotification) { sources, _ in sources.emit(.display) }
        windows.watch(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        FrontApp.set(NSWorkspace.shared.frontmostApplication.map(AppRef.init))
    }

    func stop() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        windows.watch(pid: nil)
        FrontApp.set(nil)
        finish()
    }

    private nonisolated static func handler(_ emit: @escaping @Sendable (CaptureTrigger) -> Void) -> @Sendable (NSEvent) -> Void {
        { event in
            switch event.type {
            case .keyDown: emit(.typing)
            case .scrollWheel: emit(.scroll)
            default: emit(.click)
            }
        }
    }

    private func watch(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (EventSources, pid_t?) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if let self { change(self, pid) } }
        }
        observers.append((center, token))
    }
}
