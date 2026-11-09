import CoreFoundation
import Foundation
import IOKit.ps
import RHome
import Synchronization

/// What the Mac is doing that decides how hard Time Travel may work.
struct PowerState: Sendable, Equatable {
    /// Charge in percent below which an unplugged Mac counts as low.
    static let lowCharge = 20

    var onBattery = false
    /// Percent charged, nil without a battery.
    var charge: Int?
    var lowPower = false
    var thermal = ProcessInfo.ThermalState.nominal

    /// Hot enough that the system asks apps to back off.
    var hot: Bool { thermal == .serious || thermal == .critical }

    /// Reads the power source and the process-wide power and thermal state. A few cheap calls, so any thread may ask.
    static func current() -> PowerState {
        let info = ProcessInfo.processInfo
        var state = PowerState(lowPower: info.isLowPowerModeEnabled, thermal: info.thermalState)
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return state }
        state.onBattery = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue
        let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let now = description[kIOPSCurrentCapacityKey] as? Int, let full = description[kIOPSMaxCapacityKey] as? Int, full > 0 else { continue }
            state.charge = now * 100 / full
            break
        }
        return state
    }
}

extension TimelinePowerProfile {
    /// `auto` becomes a concrete profile: the saver when Low Power Mode, a hot Mac or a nearly empty battery asks for restraint, the performance profile on
    /// power with a cool Mac, and balanced otherwise. A pinned profile stays as chosen.
    func resolved(for state: PowerState) -> TimelinePowerProfile {
        guard self == .auto else { return self }
        if state.lowPower || state.hot || (state.onBattery && (state.charge ?? 100) < PowerState.lowCharge) { return .saver }
        return state.onBattery || state.thermal == .fair ? .balanced : .performance
    }
}

extension CaptureCadence {
    /// This cadence with the profile's values in place of the capture ones, and the protections a hot Mac needs whatever the profile.
    func tuned(for setting: TimelinePowerProfile, state: PowerState) -> CaptureCadence {
        var tuned = self
        switch setting.resolved(for: state) {
        case .performance: (tuned.debounce, tuned.probeInterval, tuned.idleInterval, tuned.stillQuality, tuned.maxEdge) = (0.2, 3, 30, 0.6, 2560)
        case .saver: (tuned.debounce, tuned.probeInterval, tuned.idleInterval, tuned.stillQuality, tuned.maxEdge) = (1, 30, 120, 0.4, 1280)
        case .balanced, .auto: (tuned.debounce, tuned.probeInterval, tuned.idleInterval, tuned.stillQuality, tuned.maxEdge) = (0.5, 10, 60, 0.5, 1920)
        }
        // A tick is a probe apart, so a longer probe must not read as the Mac having slept.
        tuned.sleepHole = max(sleepHole, 2 * tuned.probeInterval)
        if state.hot {
            tuned.deferOCR = true
            tuned.compactBatch = max(compactBatch / 4, 1)
            tuned.compactRest = 2
        }
        return tuned
    }
}

/// Tells when the power source, Low Power Mode or the thermal state changes. Notifications arrive on whatever thread posts them and the power source
/// callback on the main run loop; each only calls `onChange`, which must not wait on the main actor. Safe to start twice or stop twice.
final class PowerMonitor: Sendable {
    private final class Relay: Sendable {
        let call: @Sendable () -> Void
        init(_ call: @escaping @Sendable () -> Void) { self.call = call }
    }

    private struct Registration {
        var observers: [any NSObjectProtocol]
        var source: CFRunLoopSource?
        /// The power source callback holds this without owning it, so it lives here until the source is invalidated.
        var relay: Relay
    }

    private let registration = Mutex<Registration?>(nil)

    var state: PowerState { .current() }

    func start(_ onChange: @escaping @Sendable () -> Void) {
        registration.withLock { current in
            guard current == nil else { return }
            let observers = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map {
                NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { _ in onChange() }
            }
            let relay = Relay(onChange)
            let source = IOPSNotificationCreateRunLoopSource({ context in
                if let context { Unmanaged<Relay>.fromOpaque(context).takeUnretainedValue().call() }
            }, Unmanaged.passUnretained(relay).toOpaque())?.takeRetainedValue()
            if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
            current = Registration(observers: observers, source: source, relay: relay)
        }
    }

    func stop() {
        let old = registration.withLock { current -> Registration? in
            defer { current = nil }
            return current
        }
        guard let old else { return }
        old.observers.forEach(NotificationCenter.default.removeObserver)
        if let source = old.source { CFRunLoopSourceInvalidate(source) }
    }
}
