import AppKit

/// Background work must still have an immediate keyboard stop independent of which app has focus.
@MainActor final class ComputerEmergencyStop {
    private var global: Any?
    private var local: Any?
    init(stop: @escaping @MainActor @Sendable () -> Void) {
        let handle: @Sendable (NSEvent) -> Void = { event in
            guard event.keyCode == 53, event.modifierFlags.contains([.control, .option]) else { return }
            MainActor.assumeIsolated { stop() }
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handle)
        local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { @Sendable event in handle(event); return event }
    }
    func finish() {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        global = nil; local = nil
    }
}
