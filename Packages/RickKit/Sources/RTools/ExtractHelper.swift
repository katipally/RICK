import Darwin
import Foundation
import RToolsCore
import Synchronization

/// What `rick extract FILE` does inside the child process: reads the file the way `ContentExtractor` does, with placeholders never downloaded,
/// and prints one JSON `Reply`. A watchdog ends the process if it grows by a gigabyte.
public enum ExtractHelper {
    struct Reply: Codable {
        var text: ExtractedText?
        var error: String?
        var skipped: Bool?
    }

    /// The JSON to print and whether the file was read.
    public static func run(path: String, limit: Int) -> (json: String, succeeded: Bool) {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let watchdog = ExtractWatchdog()
        watchdog.start()
        defer { watchdog.stop() }
        let reply: Reply
        do { reply = Reply(text: try ContentExtractor.extractInProcess(URL(fileURLWithPath: path), limit: limit)) } catch let failure as ContentExtractor.Failure {
            switch failure {
            case .skipped(let why): reply = Reply(error: why, skipped: true)
            case .failed(let why), .unavailable(let why): reply = Reply(error: why)
            }
        } catch { reply = Reply(error: error.localizedDescription) }
        return (String(decoding: (try? JSONEncoder().encode(reply)) ?? Data(), as: UTF8.self) + "\n", reply.text != nil)
    }
}

/// Ends the process when it has grown past `limit` since it started. Apple's PDF text extraction has grown without end on some files, and nothing from inside can stop it.
/// Exit 75 (EX_TEMPFAIL) tells the parent that the file, not the helper, was the trouble.
final class ExtractWatchdog: Sendable {
    static let exitCode: Int32 = 75
    static let growthLimit: UInt64 = 1 << 30

    private let limit: UInt64, interval: TimeInterval, onExceed: @Sendable () -> Void
    private let stopped = Mutex(false)

    init(limit: UInt64 = growthLimit, interval: TimeInterval = 0.2, onExceed: @escaping @Sendable () -> Void = { _exit(ExtractWatchdog.exitCode) }) {
        self.limit = limit; self.interval = interval; self.onExceed = onExceed
    }

    func start() {
        let baseline = Self.footprint() ?? 0
        Thread.detachNewThread { [self] in
            while !stopped.withLock({ $0 }) {
                Thread.sleep(forTimeInterval: interval)
                if let now = Self.footprint(), now > baseline, now - baseline > limit {
                    onExceed()
                    return
                }
            }
        }
    }

    func stop() { stopped.withLock { $0 = true } }

    /// The memory Activity Monitor counts for this process.
    static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}

extension ContentExtractor {
    public static let helperTimeout = Duration.seconds(30)

    /// The bundled `rick`, or nil outside the app (a test run, a command line build).
    public static let bundledHelper: URL? = {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rick")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    /// PDF and the Cocoa text formats run in the child; every other kind is read here. `inProcess` reads them here too, for tests and callers that accept the risk.
    public static func extract(_ url: URL, limit: Int = textLimit, helper: URL? = bundledHelper, inProcess: Bool = false, timeout: Duration = helperTimeout, runner: any ProcessRunning = LiveProcessRunner()) async throws -> ExtractedText {
        guard let kind = kind(of: url.lastPathComponent), kind == .pdf || kind == .rich, !inProcess else { return try extractInProcess(url, limit: limit) }
        try precheck(url, kind)
        guard let helper else { throw Failure.unavailable("the rick helper is not bundled") }
        let cap = min(limit, documentLimit)
        let result = try await runner.run(ProcessSpec(helper.path, ["extract", url.path, "--limit", String(cap)], timeout: timeout, maxBytes: cap * 6 + 4096))
        if result.timedOut { throw Failure.failed("took more than \(timeout.components.seconds) seconds") }
        if result.status == ExtractWatchdog.exitCode { throw Failure.failed("needed too much memory") }
        guard let reply = try? JSONDecoder().decode(ExtractHelper.Reply.self, from: Data(result.output.utf8)) else { throw Failure.failed("the helper stopped (\(result.status))") }
        if let text = reply.text { return text }
        throw reply.skipped == true ? Failure.skipped(reply.error ?? "skipped") : Failure.failed(reply.error ?? "unreadable")
    }
}
