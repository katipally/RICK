import Darwin
import Foundation
import RHome
import Testing

/// Opt-in: `RICK_STRESS=1 swift test --no-parallel --filter RStressTests` (suites share the machine, so run them one at a time for honest latencies). The CLI soak is `Stress/soak.sh [iterations]`. Every store lives under `RICK_STRESS_HOME` (default `/private/tmp/claude-501/rick-stress-home`), never `~/.rick`.
enum Stress {
    static let enabled = ProcessInfo.processInfo.environment["RICK_STRESS"] == "1"
    /// The latency the hot paths (tick, list page, card tap, settings set) must stay under at scale.
    static let hotPath = 0.050
    static let root: URL = {
        let path = ProcessInfo.processInfo.environment["RICK_STRESS_HOME"] ?? "/private/tmp/claude-501/rick-stress-home"
        precondition(!path.contains("/.rick"), "the stress suite never touches the real home")
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    static func home(_ name: String) throws -> RickHome {
        let url = root.appendingPathComponent(name + "-" + UUID().uuidString.prefix(6), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return RickHome(root: url)
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func peakMB() -> Double {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return status == 0 ? Double(usage.ri_lifetime_max_phys_footprint) / 1_048_576 : 0
    }

    static func report(_ scenario: String, _ detail: String) {
        let line = String(format: "STRESS | %@ | %@ | rss %.0f MB, peak %.0f MB", scenario, detail, footprintMB(), peakMB())
        print(line)
        if let path = ProcessInfo.processInfo.environment["RICK_STRESS_REPORT"], let data = (line + "\n").data(using: .utf8) {
            if let handle = FileHandle(forWritingAtPath: path) { handle.seekToEndOfFile(); handle.write(data); try? handle.close() }
            else { FileManager.default.createFile(atPath: path, contents: data) }
        }
    }
}

/// Seconds a block takes, and what it returned.
nonisolated(nonsending) func timed<T>(_ body: () async throws -> T) async rethrows -> (value: T, seconds: Double) {
    let start = ContinuousClock.now
    let value = try await body()
    let elapsed = ContinuousClock.now - start
    return (value, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
}

/// Samples of one operation, summarised the way the thresholds read them.
struct Latencies {
    private(set) var samples: [Double] = []
    mutating func add(_ seconds: Double) { samples.append(seconds) }
    var worstIndex: Int { samples.firstIndex(of: worst) ?? 0 }
    func percentile(_ p: Double) -> Double { samples.isEmpty ? 0 : samples.sorted()[min(Int(Double(samples.count) * p), samples.count - 1)] }
    var worst: Double { samples.max() ?? 0 }
    var summary: String { String(format: "n=%d p50 %.2f ms p99 %.2f ms max %.2f ms @%d", samples.count, percentile(0.5) * 1000, percentile(0.99) * 1000, worst * 1000, worstIndex) }
}

nonisolated(nonsending) func sample(_ count: Int, _ body: (Int) async throws -> Void) async rethrows -> Latencies {
    var latencies = Latencies()
    for index in 0..<count { latencies.add(try await timed { try await body(index) }.seconds) }
    return latencies
}

struct DeadlineExceeded: Error, CustomStringConvertible {
    let seconds: Double
    var description: String { "no answer within \(seconds) s (deadlock or starvation)" }
}

/// Fails the test rather than hanging it. A blocked thread cannot be cancelled, but the race still returns, so the run goes on and reports.
func withDeadline<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask { try await Task.sleep(for: .seconds(seconds)); throw DeadlineExceeded(seconds: seconds) }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// Runs `count` copies of `body` at once and waits for all, within `deadline`.
func storm(_ count: Int, deadline: Double = 120, _ body: @escaping @Sendable (Int) async -> Void) async throws {
    try await withDeadline(deadline) {
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<count { group.addTask { await body(index) } }
        }
    }
}

extension Tag { @Tag static var stress: Self }

extension Stress {
    /// The headless host built with this package, next to the test bundle unless `RICK_SOAK_BIN` says otherwise.
    static var soakBinary: URL? {
        if let path = ProcessInfo.processInfo.environment["RICK_SOAK_BIN"] { return URL(fileURLWithPath: path) }
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            let url = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("RickSoak")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// Runs the soak host to its end with `RICK_HOME` set, and says how it exited.
    static func soak(_ arguments: [String], home: RickHome) async throws -> (status: Int32, out: String, err: String) {
        guard let binary = soakBinary else { throw DeadlineExceeded(seconds: 0) }
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process(), out = Pipe(), err = Pipe()
            process.executableURL = binary
            process.arguments = arguments
            process.environment = ["RICK_HOME": home.root.path, "PATH": "/usr/bin:/bin", "HOME": home.root.path]
            process.standardOutput = out; process.standardError = err; process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { finished in
                let text = (String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
                continuation.resume(returning: (finished.terminationStatus, text.0, text.1))
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}
