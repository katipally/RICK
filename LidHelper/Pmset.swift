import Foundation
import RPower
import os

/// The only thing the helper ever runs: `pmset` with a fixed argument list, no shell, no environment.
enum Pmset {
    private static func run(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = arguments
        process.environment = [:]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    /// The one wake this helper has set, kept so the next call can cancel it by the exact time and owner `pmset` was given: a cancel matches every argument.
    private static let wake = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Replaces the scheduled wake with one at `date`, or only cancels it when nil.
    static func scheduleWake(_ date: Date?) -> Bool {
        let previous = wake.withLock { held -> String? in defer { held = nil }; return held }
        if let previous { _ = run(["schedule", "cancel", "wake", previous, PowerIdentity.wakeOwner]) }
        guard let date else { return true }
        let stamp = LidHelperRules.wakeStamp(date)
        guard run(["schedule", "wake", stamp, PowerIdentity.wakeOwner]) != nil else { return false }
        wake.withLock { $0 = stamp }
        return true
    }

    static func sleepDisabled() -> Bool? { run(["-g"]).map { LidHelperRules.sleepDisabled(pmsetOutput: $0) } }

    /// True only when `pmset -g` then reports the requested state.
    static func setSleepDisabled(_ on: Bool) -> Bool {
        _ = run(["-a", "disablesleep", on ? "1" : "0"])
        return sleepDisabled() == on
    }
}
