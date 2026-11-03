import CryptoKit
import Darwin
import Foundation
import os
import RHome

struct CUADriverPackage: Sendable {
    let executable: URL
    let bundleID: String
    let sha256: String
    static let pinnedVersion = "0.38.0"

    static func bundled(in bundle: Bundle = .main) -> CUADriverPackage? {
        guard let id = bundle.bundleIdentifier,
              let data = try? Data(contentsOf: bundle.bundleURL.appendingPathComponent("Contents/Resources/ComputerDriver/manifest.json")),
              let manifest = try? JSONDecoder().decode(JSONValue.self, from: data),
              manifest["version"] == .string(pinnedVersion), let hash = manifest["sha256"]?.string else { return nil }
        return CUADriverPackage(executable: bundle.bundleURL.appendingPathComponent("Contents/Helpers/cua-driver"), bundleID: id, sha256: hash)
    }
}

/// One private, hash-verified copy of the helper per pinned digest, shared by every driver in this process.
/// It gives the helper its own executable location outside the outer app's main-bundle layout; the reviewed
/// bytes and direct-child responsibility chain are preserved.
/// The digest is computed over the exact bytes written to the copy, so there is no gap between what was
/// checked and what runs. A reused copy must still carry the identity (inode, size, mtime, ctime) it had when
/// written; ctime cannot be set from userland, so any later write forces a fresh verified copy.
final class VerifiedDriverCopies: Sendable {
    static let shared: VerifiedDriverCopies = {
        atexit { EmbeddedCUADriver.endAll(); VerifiedDriverCopies.shared.removeAll() }
        return VerifiedDriverCopies()
    }()

    private struct Entry { let executable: URL; let stamp: [Int] }
    private static let folderPrefix = "rick-cua-bin-"
    private static let temporary = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    /// O(1) on a hit. On a miss, one streaming pass over the binary in constant memory: O(size).
    func executable(for package: CUADriverPackage) throws -> URL {
        guard package.sha256.count == 64, FileManager.default.isExecutableFile(atPath: package.executable.path) else {
            throw SoftFailure("The bundled computer driver is missing or invalid. Rebuild Rick with prepare-cua-driver.sh.")
        }
        return try entries.withLock { entries in
            if let entry = entries[package.sha256], Self.stamp(entry.executable) == entry.stamp { return entry.executable }
            if let stale = entries.removeValue(forKey: package.sha256) { try? FileManager.default.removeItem(at: stale.executable.deletingLastPathComponent()) }
            Self.sweepStale(in: Self.temporary)
            let folder = Self.temporary.appendingPathComponent(Self.folderPrefix + "\(getpid())-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                let copy = folder.appendingPathComponent("cua-driver")
                guard FileManager.default.createFile(atPath: copy.path, contents: nil, attributes: [.posixPermissions: 0o700]) else {
                    throw SoftFailure("The computer driver copy could not be created.")
                }
                let input = try FileHandle(forReadingFrom: package.executable), output = try FileHandle(forWritingTo: copy)
                defer { try? input.close() }
                var hasher = SHA256()
                while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                    hasher.update(data: chunk)
                    try output.write(contentsOf: chunk)
                }
                try output.close()
                guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == package.sha256 else {
                    throw SoftFailure("The bundled computer driver failed its integrity check. Rebuild Rick before using it.")
                }
                guard let stamp = Self.stamp(copy) else { throw SoftFailure("The computer driver copy could not be inspected.") }
                entries[package.sha256] = Entry(executable: copy, stamp: stamp)
                return copy
            } catch { try? FileManager.default.removeItem(at: folder); throw error }
        }
    }

    /// Removes the copies of crashed or killed Rick processes, which never reached `removeAll`. A folder is named for its owner's pid
    /// (`rick-cua-bin-PID-UUID`); one with no live owner, or in the older name without a pid, goes. O(entries in `directory`).
    static func sweepStale(in directory: URL, alive: (Int32) -> Bool = processIsAlive) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(folderPrefix) {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard let kind = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), kind.isDirectory == true, kind.isSymbolicLink != true else { continue }
            if let owner = Int32(name.dropFirst(folderPrefix.count).prefix { $0.isNumber }), alive(owner) { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    func removeAll() {
        let gone = entries.withLock { entries in defer { entries = [:] }; return entries.values }
        for entry in gone { try? FileManager.default.removeItem(at: entry.executable.deletingLastPathComponent()) }
    }

    private static func stamp(_ url: URL) -> [Int]? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return [Int(info.st_dev), Int(info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec,
                info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
}

func processIsAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

protocol CUACalling: Sendable {
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue
    func close() async
}

protocol CUAConnection: Sendable {
    func callTool(name: String, arguments: JSONValue) async throws -> JSONValue
    func close() async
}
extension MCPConnection: CUAConnection {}

/// One connection per session label. The daemon keeps a session, and its agent cursor, with the connection that made it, so a label always
/// goes back to the same connection. Calls on one label run in turn; calls on different labels run together. A failed connection is dropped
/// and replaced on the next call; the daemon is not affected.
actor ConnectionTable {
    private let make: @Sendable () -> any CUAConnection
    private var connections: [String: any CUAConnection] = [:]
    private var busy: Set<String> = []
    private var queue: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(make: @escaping @Sendable () -> any CUAConnection) { self.make = make }

    func call(_ key: String, _ name: String, _ arguments: JSONValue) async throws -> JSONValue {
        if !busy.insert(key).inserted { await withCheckedContinuation { queue[key, default: []].append($0) } }
        defer { leave(key) }
        try Task.checkCancellation()
        let connection = connections[key] ?? make()
        connections[key] = connection
        do { return try await connection.callTool(name: name, arguments: arguments) }
        catch { connections[key] = nil; await connection.close(); throw error }
    }

    private func leave(_ key: String) {
        if queue[key]?.isEmpty == false { queue[key]?.removeFirst().resume() } else { busy.remove(key); queue[key] = nil }
    }

    func closeAll() async {
        let open = connections.values; connections = [:]
        for connection in open { await connection.close() }
    }
}

/// The daemon is a direct child of Rick, preserving macOS responsibility attribution. No executable
/// or permission mode comes from a model argument or MCP configuration. A failed call is never replayed.
actor EmbeddedCUADriver: CUACalling {
    private let package: CUADriverPackage
    private var daemon: Process?
    private var table: ConnectionTable?
    private var directory: URL?
    private var startTask: Task<Void, any Error>?
    private var closed = false
    private var ready = false

    init(package: CUADriverPackage) { self.package = package }

    private static let folderPrefix = "rick-cua-"
    private static let temporary = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    private static let swept: Void = sweepOrphans(in: temporary)
    /// Daemons this process started, by pid, with their folders. A daemon outlives a Rick that exits without closing it.
    private static let live = OSAllocatedUnfairLock(initialState: [pid_t: URL]())

    /// The owner pid in a folder name `rick-cua-<pid>-<uuid>`. Other names, such as `rick-cua-bin-…` and the older `rick-cua-<uuid>`, have none.
    static func owner(ofFolder name: String) -> Int32? {
        guard name.hasPrefix(folderPrefix) else { return nil }
        let rest = name.dropFirst(folderPrefix.count)
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard digits.count <= 7, rest.dropFirst(digits.count).first == "-", rest.dropFirst(digits.count + 1).count == 36 else { return nil }
        return Int32(digits)
    }

    static func runsDriver(_ pid: Int32) -> Bool {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &path, UInt32(path.count)) > 0 && URL(fileURLWithPath: String(cString: path)).lastPathComponent == "cua-driver"
    }

    /// Ends the daemon of every folder whose owner is gone, then removes the folder. The daemon is ended only if its pid still runs a
    /// `cua-driver`, so a reused pid is safe. Folders of live owners and every other name are left alone. O(entries in `directory`).
    static func sweepOrphans(in directory: URL, ownerAlive: (Int32) -> Bool = processIsAlive, isDriver: (Int32) -> Bool = runsDriver, terminate: (Int32) -> Void = { kill($0, SIGTERM) }) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            guard let owner = owner(ofFolder: name), !ownerAlive(owner) else { continue }
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            guard let kind = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), kind.isDirectory == true, kind.isSymbolicLink != true else { continue }
            let text = (try? String(contentsOf: folder.appendingPathComponent("driver.pid"), encoding: .utf8)) ?? ""
            if let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, pid != getpid(), isDriver(pid) { terminate(pid) }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Runs at process exit, where no actor is available: ends the daemons still running and removes their folders.
    static func endAll() {
        let running = live.withLock { defer { $0 = [:] }; return $0 }
        for (pid, folder) in running {
            kill(pid, SIGTERM)
            for _ in 0..<10 where processIsAlive(pid) { usleep(20_000) }
            if processIsAlive(pid) { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static let allowed: Set<String> = ["health_report", "check_permissions", "list_windows", "get_window_state", "launch_app",
        "click", "type_text", "set_value", "press_key", "hotkey", "invoke_menu", "scroll", "drag", "move_cursor", "verify_state", "end_session", "page",
        "get_browser_state", "browser_prepare", "browser_click", "browser_navigate"]

    static func environment(bundleID: String, home: URL) -> [String: String] {
        // In particular, do not inherit CUA permission overrides, CDP endpoints, DYLD injection,
        // debug trust roots, telemetry settings, or an agent-supplied executable search path.
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
         "TMPDIR": NSTemporaryDirectory(), "CUA_HOME": home.path,
         "CUA_DRIVER_RS_HOME": home.path, "CUA_DRIVER_HOME": home.path,
         "CUA_DRIVER_EMBEDDED": "1", "CUA_DRIVER_HOST_BUNDLE_ID": bundleID,
         "CUA_DRIVER_PERMISSION_MODE": "standard", "CUA_DRIVER_RS_UPDATE_CHECK": "false",
         "DO_NOT_TRACK": "1", "CUA_TELEMETRY": "0"]
    }

    /// Concurrent callers wait for the one launch in progress.
    private func start() async throws {
        try Task.checkCancellation()
        guard !closed else { throw SoftFailure("Background computer session ended. Start a new turn.") }
        if ready {
            guard daemon?.isRunning == true else { await close(); throw SoftFailure("The computer driver exited. No action was retried.") }
            return
        }
        if let startTask { return try await startTask.value }
        let task = Task { try await launch() }
        startTask = task
        defer { startTask = nil }
        try await task.value
    }

    private func launch() async throws {
        do {
            let executable = try VerifiedDriverCopies.shared.executable(for: package)
            // Darwin sockaddr_un has a 104-byte sun_path. The per-user TMPDIR can already be
            // ~80 bytes long, so use a short, randomly named, owner-only directory instead.
            _ = Self.swept
            let folder = Self.temporary.appendingPathComponent(Self.folderPrefix + "\(getpid())-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            directory = folder
            let socket = folder.appendingPathComponent("driver.sock")
            let environment = Self.environment(bundleID: package.bundleID, home: folder.appendingPathComponent("state"))
            let process = Process()
            process.executableURL = executable
            process.arguments = ["serve", "--embedded", "--permission-mode", "standard", "--socket", socket.path,
                                 "--pid-file", folder.appendingPathComponent("driver.pid").path]
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            daemon = process
            Self.live.withLock { $0[process.processIdentifier] = folder }
            RickLog.debug("Computer driver launched as a direct child (pid \(process.processIdentifier)).")
            let deadline = ContinuousClock.now + .seconds(10)
            while !FileManager.default.fileExists(atPath: socket.path) {
                try Task.checkCancellation()
                guard !closed, process.isRunning, .now < deadline else { throw SoftFailure("The embedded computer driver did not become ready.") }
                try await Task.sleep(for: .milliseconds(30))
            }
            var settings = MCPServerConfig(name: "rick-computer-driver", transport: .stdio, command: executable.path,
                args: ["mcp", "--embedded", "--socket", socket.path])
            settings.protocolVersion = "2025-06-18"
            let config = settings
            let connections = ConnectionTable { MCPConnection(config: config, timeout: .seconds(20), launchEnvironment: environment, responseLimit: 8_388_608) }
            table = connections
            RickLog.debug("Computer driver socket is ready; checking host identity.")
            let health = try await connections.call("", "health_report", .object(["include": .array([.string("bundle_identity")])]))
            try Self.validateIdentity(health, bundleID: package.bundleID, hostPID: ProcessInfo.processInfo.processIdentifier)
            RickLog.debug("Computer driver host identity verified.")
            let permissions = try await connections.call("", "check_permissions", .object([:]))
            guard permissions["isError"] != .bool(true), permissions["structuredContent"]?["source"]?["attribution"] == .string("host") else {
                throw SoftFailure("The computer driver could not verify Rick as its permission owner.")
            }
            try Task.checkCancellation()
            guard !closed, process.isRunning else { throw CancellationError() }
            ready = true
        } catch { await close(); throw error }
    }

    static func validateIdentity(_ result: JSONValue, bundleID: String, hostPID: Int32) throws {
        let identity = result["structuredContent"]?["checks"]?.array?.first { $0["name"] == .string("bundle_identity") }
        guard result["isError"] != .bool(true), identity?["status"] == .string("pass"),
              identity?["data"]?["bundle_identifier"] == .string(bundleID),
              identity?["data"]?["identity_source"] == .string("parent_application"),
              identity?["data"]?["parent_process_id"] == .number(Double(hostPID)) else {
            throw SoftFailure("The computer driver failed host identity verification. Background input is disabled for this turn.")
        }
    }

    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        guard Self.allowed.contains(name) else { throw SoftFailure("This driver operation is not exposed by Rick.") }
        try await start()
        try Task.checkCancellation()
        guard !closed, let table else { throw CancellationError() }
        do { return try await table.call(arguments["session"]?.string ?? "", name, .object(arguments)) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // A failed or timed-out call ends only its own connection. The daemon is closed only once it has exited.
            if daemon?.isRunning != true { await close() }
            let reason = error.localizedDescription
            throw SoftFailure(reason.contains("partially") ? reason : reason + " It may have partially completed; look before repeating.")
        }
    }

    func close() async {
        closed = true; ready = false
        let connections = table; table = nil
        await connections?.closeAll()
        if let daemon, daemon.isRunning {
            let pid = daemon.processIdentifier
            if pid > 0, pid != getpid() { kill(pid, SIGTERM) }
            // Reap only our own child. Never kill a driver belonging to another Rick instance.
            for _ in 0..<20 {
                if !daemon.isRunning { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            if daemon.isRunning, pid > 0, pid != getpid() { kill(pid, SIGKILL) }
        }
        if let daemon { Self.live.withLock { $0[daemon.processIdentifier] = nil } }
        daemon = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }
}

/// Read-only diagnostics exercise the shipped process/permission-attribution path, without capturing
/// the screen, enabling browser debugging, or sending input to any app.
public enum ComputerDriverDiagnostics {
    public static var isBundled: Bool { CUADriverPackage.bundled() != nil }

    public static func check() async -> String {
        RickLog.debug("Starting read-only background driver diagnostics.")
        guard let package = CUADriverPackage.bundled() else { return "Background driver is not bundled. Prepare it and rebuild Rick." }
        let client = EmbeddedCUADriver(package: package)
        do {
            let result = try await client.call("check_permissions", [:])
            let message = permissionReport(result, host: .current, identity: .current)
            await client.close()
            RickLog.debug("Read-only background driver diagnostics completed.")
            return message
        } catch {
            await client.close()
            return "Background driver check failed: \(error.localizedDescription)"
        }
    }

    static func permissionReport(_ result: JSONValue, host: ComputerPermissions, identity: ComputerAppIdentity) -> String {
        func state(_ value: JSONValue?) -> String {
            switch value { case .bool(true): "allowed"; case .bool(false): "not allowed"; default: "unknown" }
        }
        let permissions = result["structuredContent"]
        let ax = state(permissions?["accessibility"])
        let capture = state(permissions?["screen_recording"])
        var message = "Background driver \(CUADriverPackage.pinnedVersion) verified; permissions belong to Rick. Driver Accessibility: \(ax). Screen Recording: \(capture).\nRick process Accessibility: \(host.accessibility ? "allowed" : "not allowed"). Screen Recording: \(host.screenRecording ? "allowed" : "not allowed").\nRunning copy: \(identity.path)\n\(identity.signingSummary)"
        if permissions?["accessibility"] != .bool(host.accessibility) || permissions?["screen_recording"] != .bool(host.screenRecording) {
            message += "\nThe driver and Rick process disagree. Restart this copy and check again; driver input is not certified by an enabled Settings switch."
        } else if !host.accessibility || !host.screenRecording {
            message += "\nAn enabled Settings entry may belong to another signature or copy. Check this exact running copy; restart after a Screen Recording change if macOS requests it."
        }
        return message
    }
}
