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
        atexit { VerifiedDriverCopies.shared.removeAll() }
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
    static func sweepStale(in directory: URL, alive: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) {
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

protocol CUACalling: Sendable {
    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue
    func close() async
}

/// The daemon is a direct child of Rick, preserving macOS responsibility attribution. No executable
/// or permission mode comes from a model argument or MCP configuration. A failed call is never replayed.
actor EmbeddedCUADriver: CUACalling {
    private let package: CUADriverPackage
    private var daemon: Process?
    private var connection: MCPConnection?
    private var directory: URL?
    private var starting = false
    private var closed = false
    private var ready = false
    private var busy = false

    init(package: CUADriverPackage) { self.package = package }

    static let allowed: Set<String> = ["health_report", "check_permissions", "list_windows", "get_window_state", "launch_app",
        "click", "type_text", "press_key", "scroll", "drag", "move_cursor", "page",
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

    private func start() async throws {
        try Task.checkCancellation()
        guard !closed else { throw SoftFailure("Background computer session ended. Start a new turn.") }
        if ready {
            guard daemon?.isRunning == true else { await close(); throw SoftFailure("The computer driver exited. No action was retried.") }
            return
        }
        guard !starting else { throw SoftFailure("The computer driver is still starting.") }
        starting = true
        defer { starting = false }
        do {
            let executable = try VerifiedDriverCopies.shared.executable(for: package)
            // Darwin sockaddr_un has a 104-byte sun_path. The per-user TMPDIR can already be
            // ~80 bytes long, so use a short, randomly named, owner-only directory instead.
            let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("rick-cua-" + UUID().uuidString, isDirectory: true)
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
            RickLog.info("Computer driver launched as a direct child (pid \(process.processIdentifier)).")
            let deadline = ContinuousClock.now + .seconds(10)
            while !FileManager.default.fileExists(atPath: socket.path) {
                try Task.checkCancellation()
                guard !closed, process.isRunning, .now < deadline else { throw SoftFailure("The embedded computer driver did not become ready.") }
                try await Task.sleep(for: .milliseconds(30))
            }
            var config = MCPServerConfig(name: "rick-computer-driver", transport: .stdio, command: executable.path,
                args: ["mcp", "--embedded", "--socket", socket.path])
            config.protocolVersion = "2025-06-18"
            let rpc = MCPConnection(config: config, timeout: .seconds(20), launchEnvironment: environment, responseLimit: 8_388_608)
            connection = rpc
            RickLog.info("Computer driver socket is ready; checking host identity.")
            let health = try await rpc.callTool(name: "health_report", arguments: .object(["include": .array([.string("bundle_identity")])]))
            try Self.validateIdentity(health, bundleID: package.bundleID, hostPID: ProcessInfo.processInfo.processIdentifier)
            RickLog.info("Computer driver host identity verified.")
            let permissions = try await rpc.callTool(name: "check_permissions", arguments: .object([:]))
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
        guard !busy else { throw SoftFailure("Wait for the active background computer operation.") }
        busy = true
        defer { busy = false }
        try await start()
        try Task.checkCancellation()
        guard !closed, let connection else { throw CancellationError() }
        do { return try await connection.callTool(name: name, arguments: .object(arguments)) }
        catch { await close(); throw error }
    }

    func close() async {
        closed = true; ready = false
        let rpc = connection; connection = nil
        await rpc?.close()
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
        RickLog.info("Starting read-only background driver diagnostics.")
        guard let package = CUADriverPackage.bundled() else { return "Background driver is not bundled. Prepare it and rebuild Rick." }
        let client = EmbeddedCUADriver(package: package)
        do {
            let result = try await client.call("check_permissions", [:])
            let message = permissionReport(result, host: .current, identity: .current)
            await client.close()
            RickLog.info("Read-only background driver diagnostics completed.")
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
