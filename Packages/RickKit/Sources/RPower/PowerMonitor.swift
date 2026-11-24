import Foundation
import IOKit.ps

public struct PowerSnapshot: Equatable, Sendable {
    /// The internal battery's charge, or nil on a Mac without one.
    public var percent: Int?
    public var onBattery: Bool
    public var lowPower: Bool
    public init(percent: Int?, onBattery: Bool, lowPower: Bool) { self.percent = percent; self.onBattery = onBattery; self.lowPower = lowPower }
}

/// Watches the battery and Low Power Mode and reports a snapshot at start and on every change, on the main actor.
@MainActor public final class PowerMonitor {
    private var source: CFRunLoopSource?
    private var observer: NSObjectProtocol?
    private var last: PowerSnapshot?
    private let onChange: (PowerSnapshot) -> Void

    public init(onChange: @escaping (PowerSnapshot) -> Void) { self.onChange = onChange }
    isolated deinit { stop() }

    public nonisolated static func read() -> PowerSnapshot {
        var percent: Int?, onBattery = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for source in sources {
                guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                      description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                onBattery = description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
                if let current = description[kIOPSCurrentCapacityKey] as? Int, let full = description[kIOPSMaxCapacityKey] as? Int, full > 0 { percent = min(100, current * 100 / full) }
            }
        }
        return PowerSnapshot(percent: percent, onBattery: onBattery, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// Attaches to the main run loop and reports the current state at once. Calling it again does nothing.
    public func start() {
        guard source == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let created = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            MainActor.assumeIsolated { Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue().publish() }
        }, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), created, .defaultMode)
        source = created
        observer = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish() }
        }
        publish()
    }

    public func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        (source, observer, last) = (nil, nil, nil)
    }

    private func publish() {
        let snapshot = Self.read()
        guard snapshot != last else { return }
        last = snapshot
        onChange(snapshot)
    }
}
