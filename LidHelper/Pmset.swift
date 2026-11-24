import Foundation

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

    /// `pmset -g` prints a `SleepDisabled` line with 1 or 0.
    static func sleepDisabled() -> Bool? {
        guard let text = run(["-g"]) else { return nil }
        for line in text.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.first == "SleepDisabled" { return words.dropFirst().first == "1" }
        }
        return false
    }

    /// True only when `pmset -g` then reports the requested state.
    static func setSleepDisabled(_ on: Bool) -> Bool {
        _ = run(["-a", "disablesleep", on ? "1" : "0"])
        return sleepDisabled() == on
    }
}
