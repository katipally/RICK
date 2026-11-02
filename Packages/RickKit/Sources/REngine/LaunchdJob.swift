import Foundation

/// What `launchctl print gui/<uid>/<label>` says about the login item's job. `SMAppService` reporting `.enabled` is not proof the job runs:
/// a signing change leaves it enabled while launchd kills it on launch, so the job itself is checked.
public enum LaunchdJob: Equatable, Sendable {
    case notLoaded
    case neverRan
    case running(pid: Int)
    case exitedCleanly
    case killed(reason: String)
    case failed(code: Int)

    public var isHealthy: Bool { if case .running = self { true } else if self == .exitedCleanly { true } else { false } }

    public var summary: String {
        switch self {
        case .notLoaded: "launchd has no such job"
        case .neverRan: "launchd has not started the job yet"
        case .running(let pid): "the job is running (pid \(pid))"
        case .exitedCleanly: "the job ran and exited cleanly (a second copy yields to the running app)"
        case .killed(let reason): "launchd killed the job: \(reason). This usually means the app was re-signed after the login item was registered; turn it off and on again"
        case .failed(let code): "the job exited with code \(code)"
        }
    }

    public static func parse(_ output: String) -> LaunchdJob {
        func value(_ key: String) -> String? {
            output.split(separator: "\n").lazy.compactMap { line -> String? in
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == 2 && parts[0] == key ? parts[1] : nil
            }.first
        }
        guard !output.isEmpty, !output.contains("Could not find service") else { return .notLoaded }
        if let reason = ["OS_REASON_CODESIGNING", "Launch Constraint Violation"].first(where: output.contains) { return .killed(reason: reason) }
        if value("state") == "running", let pid = value("pid").flatMap(Int.init) { return .running(pid: pid) }
        if let signal = value("last terminating signal") { return .killed(reason: signal) }
        guard let runs = value("runs").flatMap(Int.init), runs > 0 else { return .neverRan }
        guard let code = value("last exit code") else { return .exitedCleanly }
        return Int(code) == 0 ? .exitedCleanly : Int(code).map { .failed(code: $0) } ?? .exitedCleanly
    }
}
