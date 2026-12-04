import Foundation

/// What the system asks of the app's own work: Low Power Mode, and a thermal state of serious or worse. One instance, so each screen reads a flag and none observes the notifications itself.
@MainActor @Observable
final class PerformanceMode {
    static let shared = PerformanceMode()

    private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private(set) var hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    /// Either one: work that can wait or run slower should.
    var constrained: Bool { lowPower || hot }

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        observers = [
            NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
        ]
    }

    private func refresh() {
        let info = ProcessInfo.processInfo
        let power = info.isLowPowerModeEnabled, thermal = info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        if power != lowPower { lowPower = power }
        if thermal != hot { hot = thermal }
    }
}
