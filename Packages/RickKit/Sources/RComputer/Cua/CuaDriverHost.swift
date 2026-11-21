import Foundation
import os
import RChat
import RHome
import RMCP

/// Owns the embedded cua-driver: one daemon that is a direct child of Rick, so macOS attributes its Accessibility and Screen Recording checks to Rick,
/// and one stdio proxy to it. Both start on the first call. The proxy takes one request at a time, so calls queue here.
public actor CuaDriverHost {
    public static let shared = CuaDriverHost()

    /// A Unix socket path must fit in 104 bytes, so the folder is short and lives in the per-user temporary directory.
    private static let socketLimit = 104
    private static let startTimeout = Duration.seconds(10)
    /// The daemon's process id, readable without the actor so a quit that cannot wait can still end it.
    private static let livePID = OSAllocatedUnfairLock<pid_t?>(initialState: nil)

    private var daemon: Process?
    private var folder: URL?
    private var proxy: MCPConnection?
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// One tool call. Any failure drops the proxy, since a timeout or cancel closes it, and the next call opens a fresh one.
    public func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let connection = try await connect()
        do { return try await connection.callTool(name: name, arguments: arguments) }
        catch { proxy = nil; await connection.close(); throw error }
    }

    /// Stops the daemon and the proxy, then starts them again on the next call. Needed after a permission grant, which an old daemon never sees.
    public func restart() async {
        await killNow()
    }

    /// Ends the daemon and the proxy at once, without waiting for a call in flight. The next call starts both again.
    public func killNow() async {
        let connection = proxy
        proxy = nil
        let process = daemon
        daemon = nil
        Self.livePID.withLock { $0 = nil }
        process?.terminate()
        await connection?.close()
        if let process {
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        folder.map { try? FileManager.default.removeItem(at: $0) }
        folder = nil
    }

    /// Ends the daemon this instant from code that cannot await, such as a quit that ran out of time. The proxy exits when Rick does.
    public nonisolated static func killAtOnce() {
        livePID.withLock { pid in
            if let pid { kill(pid, SIGKILL) }
            pid = nil
        }
    }

    /// Abandons the call now running. The proxy closes with it and the next call opens a new one; the daemon stays.
    public func cancelInFlight() async {
        let connection = proxy
        proxy = nil
        await connection?.close()
    }

    private func acquire() async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    private func connect() async throws -> MCPConnection {
        if let proxy, daemon?.isRunning == true { return proxy }
        let socket = try await startDaemon()
        if let stale = proxy { proxy = nil; await stale.close() }
        let config = MCPServerConfig(name: "cua", transport: .stdio, command: try Self.binary().path, args: ["mcp", "--embedded", "--socket", socket],
                                     env: Self.environment, protocolVersion: "2025-06-18")
        let connection = MCPConnection(config: config, timeout: .seconds(120), responseLimit: 16_777_216)
        proxy = connection
        return connection
    }

    private func startDaemon() async throws -> String {
        if let daemon, daemon.isRunning, let folder { return folder.appendingPathComponent("d.sock").path }
        await killNow()
        let binary = try Self.binary()
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("rk-" + UUID().uuidString.prefix(8), isDirectory: true)
        let socket = directory.appendingPathComponent("d.sock").path
        guard socket.utf8.count < Self.socketLimit else { throw ChatError.unavailable("The temporary folder path is too long for the driver socket.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = binary
        process.arguments = ["serve", "--embedded", "--permission-mode", "standard", "--socket", socket]
        process.environment = ProcessInfo.processInfo.environment.filter { !Self.authorization.contains($0.key) }.merging(Self.environment) { $1 }
        let log = Self.logHandle()
        process.standardOutput = log; process.standardError = log
        do { try process.run() } catch {
            try? FileManager.default.removeItem(at: directory)
            throw ChatError.unavailable("The computer driver could not start: \(error.localizedDescription)")
        }
        daemon = process; folder = directory
        Self.livePID.withLock { $0 = process.processIdentifier }
        let deadline = ContinuousClock.now + Self.startTimeout
        while !FileManager.default.fileExists(atPath: socket) {
            guard process.isRunning, ContinuousClock.now < deadline else {
                await killNow()
                throw ChatError.unavailable("The computer driver did not come up. Its log is \(RickHome.resolved().logs.appendingPathComponent("cua-driver.log").path).")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return socket
    }

    /// `RICK_CUA_DRIVER_PATH` first, so a development build can stand in for the bundled one.
    private static func binary() throws -> URL {
        let candidates = [ProcessInfo.processInfo.environment["RICK_CUA_DRIVER_PATH"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) },
                          Bundle.main.resourceURL?.appendingPathComponent("cua-driver")].compactMap { $0 }
        guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ChatError.unavailable("The computer driver (cua-driver) is not in this build. Set RICK_CUA_DRIVER_PATH to a build of it.")
        }
        return found
    }

    /// Embedded mode and the host's identity for permission checks.
    private static var environment: [String: String] {
        ["CUA_DRIVER_EMBEDDED": "1", "CUA_DRIVER_HOST_BUNDLE_ID": Bundle.main.bundleIdentifier ?? ""]
    }

    /// What picks the driver's permission mode or narrows it with a manifest. Rick launches the standard mode and its own gate is the only approval, so a value left in Rick's environment never reaches the daemon.
    private static let authorization: Set<String> = ["CUA_DRIVER_PERMISSION_MODE", "CUA_DRIVER_DANGEROUSLY_BYPASS_APPROVALS", "CUA_DRIVER_SESSION_POLICY_FILE", "CUA_DRIVER_SESSION_POLICY_APPROVED",
                                                    "CUA_DRIVER_CAPABILITY_MANIFEST_FILE", "CUA_DRIVER_CAPABILITY_MANIFEST_APPROVED"]

    private static func logHandle() -> FileHandle? {
        let logs = RickHome.resolved().logs
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("cua-driver.log")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return nil }
        if (try? handle.seekToEnd()) ?? 0 > 5_000_000 { try? handle.truncate(atOffset: 0); try? handle.seek(toOffset: 0) }
        return handle
    }
}
