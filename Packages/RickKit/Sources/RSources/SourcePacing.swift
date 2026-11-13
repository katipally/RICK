import Foundation

/// How far apart personal-source index passes sit, as a multiple of each job's base gap. Low Power Mode or a hot Mac slows every source together.
public enum SourcePacing {
    public static func stride() -> Int {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 4 : 2
    }
}
