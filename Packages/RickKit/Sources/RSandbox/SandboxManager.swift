import CryptoKit
import Darwin
import Foundation
import RChat
import RHome
import RMCP

/// A running task VM. Holds its access token, so it is never logged or written to a setting.
public struct SandboxVM: Sendable, Equatable {
    /// Who holds the VM: a task id, or `chat`.
    public let owner: String
    /// The lume VM name, and the name of its MCP server.
    public let name: String
    /// The VM's address on the host-only network.
    public let address: String
    /// The VM's `/mcp` endpoint, through a relay on this Mac's loopback.
    public let mcpURL: URL
    let token: String
    let sharedFolder: String?

    /// The cua-driver tools of the VM (`click`, `type_text`, `get_window_state`, ...) as an MCP server, so `find_mcp_tools` and `call_mcp_tool` drive it like any other.
    /// It carries the VM's token: add it to the registry for this task only and never save it to `mcp.json`.
    public var mcpServer: MCPServerConfig {
        MCPServerConfig(name: name, transport: .http, url: mcpURL.absoluteString, headers: ["Authorization": "Bearer \(token)"], protocolVersion: "2025-06-18")
    }

    /// What the task's model needs to know about where it is.
    public var guidance: String {
        var text = """
        This task runs inside a throwaway macOS VM, not on the user's Mac. The VM has none of the user's logins, accounts or files, and it is deleted when the task ends, so put everything the user needs in your report.
        See and control it with the MCP server "\(name)": find_mcp_tools with that server, then call_mcp_tool (get_desktop_state, get_window_state, click, type_text, press_key, hotkey, scroll, list_apps). Run shell commands in it with the sandbox tool, action exec.
        """
        if let sharedFolder { text += "\nThe folder \"\(sharedFolder)\" is shared into the VM read-only at /Volumes/My Shared Files/\(sharedFolder). Nothing written there reaches the Mac." }
        return text
    }

    /// A PNG of the VM's screen, at most 1280 pixels on the long edge.
    public func screenshot() async throws -> Data {
        let result = try await GuestEndpoint(url: mcpURL, token: token).call("get_desktop_state", .object(["max_image_dimension": .number(1280)]))
        guard let encoded = result["content"]?.array?.first(where: { $0["type"]?.string == "image" })?["data"]?.string, let png = Data(base64Encoded: encoded) else {
            throw SandboxError.guestUnreachable("The VM sent no screenshot. Its Screen Recording permission may be missing.")
        }
        return png
    }
}

public struct SandboxStatus: Sendable, Equatable {
    public enum Image: Sendable, Equatable { case missing, downloading(Double?), ready, failed(String) }
    public var enabled: Bool
    public var lumeInstalled: Bool
    public var lumeRunning: Bool
    public var image: Image
    public var running: [String]
    public var waiting: Int
    public var kept: [String]

    public var summary: String {
        var lines = ["Sandbox: \(enabled ? "on" : "off"). lume: \(lumeInstalled ? (lumeRunning ? "running" : "installed, not running") : "not installed")."]
        switch image {
        case .missing: lines.append("Base image: not downloaded yet.")
        case .downloading(let percent): lines.append("Base image: downloading" + (percent.map { " (\(Int($0))%)" } ?? "") + ".")
        case .ready: lines.append("Base image: ready.")
        case .failed(let reason): lines.append("Base image: \(reason)")
        }
        lines.append(running.isEmpty ? "No task VMs running." : "Task VMs running: " + running.joined(separator: ", ") + (waiting > 0 ? ", \(waiting) waiting for a slot." : "."))
        if !kept.isEmpty { lines.append("Kept VMs: " + kept.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }
}

/// Runs delegated tasks in throwaway macOS VMs: one APFS clone of a golden image per task, booted headless, driven through the guest's cua-spacesd, deleted afterwards.
/// At most `sandbox_max_vms` (at most 2, the Apple limit) run at once; the rest queue in order. Everything here is bounded: a missing lume, a failed boot or a slow network ends in a plain error, never a hang.
public actor SandboxManager {
    public typealias Update = @Sendable (String) async -> Void

    static let vmPrefix = "rick-vm-", keptPrefix = "rick-kept-", goldenPrefix = "rick-golden-"
    static let guestPort: UInt16 = 3211
    /// A cold macOS boot reaches the login session in under a minute; the rest is headroom for a loaded Mac.
    private static let bootLimit = Duration.seconds(180)
    private static let daemonLimit = Duration.seconds(180)
    private static let shellLimit = Duration.seconds(30)
    /// A pull that reports no new percentage for this long has stalled.
    private static let stallLimit = Duration.seconds(600)
    /// A conservative floor for the downloaded base image plus a few clones; lume does not report an image's size before it pulls.
    private static let minimumFreeBytes: Int64 = 30 << 30
    /// A stopped VM with no owner file is left alone this long, in seconds, so one that is still being set up is never taken.
    private static let unownedAge: TimeInterval = 3600

    private struct Entry { let vm: SandboxVM; let relay: LoopbackRelay }
    private struct Waiter { let id: UUID; let continuation: CheckedContinuation<Void, Error> }
    /// One image download, shared by everyone who needs the image. It is cancelled when its last waiter leaves or Stop Everything runs.
    private struct Pull { let work: Task<String, Error>; var waiters: [UUID: CheckedContinuation<String, Error>] = [:]; var cancelled = false }

    private let directory: URL
    private let settings: @Sendable () async -> SandboxConfig
    private let guestPort: UInt16
    private let registry: MCPRegistry?
    private let server = LumeServer()
    private var client: LumeClient?
    private var live: [String: Entry] = [:]
    private var booting: [String: Task<SandboxVM, Error>] = [:]
    private var waiters: [Waiter] = []
    private var used = 0, limit = 2
    private var pulls: [String: Pull] = [:]
    private var imageFailure: String?

    /// `directory` is `RickHome.sandbox`. `settings` is read on every use, so a change in Settings applies to the next task.
    /// With a `registry`, each VM's MCP server is attached while the VM lives, so `find_mcp_tools` and `call_mcp_tool` reach it.
    public init(directory: URL, registry: MCPRegistry? = nil, settings: @escaping @Sendable () async -> SandboxConfig) {
        self.init(directory: directory, registry: registry, guestPort: Self.guestPort, settings: settings)
    }

    init(directory: URL, registry: MCPRegistry?, guestPort: UInt16, settings: @escaping @Sendable () async -> SandboxConfig) {
        self.directory = directory; self.registry = registry; self.guestPort = guestPort; self.settings = settings
    }

    // MARK: Lifecycle

    /// The VM for `owner`, booting one if it has none: clone, boot, wait for the guest daemon. Queues while every slot is taken. Cancel the caller to abandon the wait; its half-built VM is deleted.
    /// `update` hears each phase, for a task's journal.
    public func acquire(for owner: String, update: Update? = nil) async throws -> SandboxVM {
        if let vm = live[owner]?.vm { return vm }
        if let task = booting[owner] { return try await task.value }
        let config = await settings()
        guard config.enabled else { throw SandboxError.disabled }
        if let vm = live[owner]?.vm { return vm }
        if let task = booting[owner] { return try await task.value }
        limit = config.maxVMs
        let task = Task { try await boot(owner, config, update) }
        booting[owner] = task
        defer { booting[owner] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The VM `owner` holds, if any.
    public func current(for owner: String) -> SandboxVM? { live[owner]?.vm }

    /// A PNG of `vm`'s screen, saved beside its other files, which are deleted with the VM.
    public func screenshot(of vm: SandboxVM) async throws -> URL {
        let file = vms.appending(path: "\(vm.name)/screen-\(Int(Date.now.timeIntervalSince1970)).png")
        try await vm.screenshot().write(to: file, options: .atomic)
        return file
    }

    /// Ends `vm`'s task: stops it, then deletes it, or keeps it (renamed, so the reaper leaves it) when `keep` is true or, if nil, when Settings says so. Frees its slot.
    public func release(_ vm: SandboxVM, keep: Bool? = nil) async {
        guard let entry = live[vm.owner], entry.vm.name == vm.name else { return }
        live[vm.owner] = nil
        entry.relay.stop()
        await registry?.detach(vm.name)
        let keeping: Bool
        if let keep { keeping = keep } else { keeping = await settings().keepVMs }
        if let client { await Task { await retire(vm.name, keep: keeping, client: client) }.value }
        freeSlot()
    }

    /// Stop Everything: abandons queued and booting acquisitions and any image download, and deletes every task VM, waiting at most 20 seconds. A leftover is deleted by `reapOrphans` at the next launch.
    public func stopAll() async {
        cancelPending()
        let entries = Array(live.values)
        live.removeAll()
        entries.forEach { $0.relay.stop() }
        for entry in entries { await registry?.detach(entry.vm.name) }
        if let client {
            await Self.within(.seconds(20)) {
                await withTaskGroup(of: Void.self) { group in
                    for entry in entries { group.addTask { await Self.retire(entry.vm.name, keep: false, client: client, directory: self.directory) } }
                }
            }
        }
        entries.forEach { _ in freeSlot() }
    }

    /// Quit: like `stopAll` but gives up after 3 seconds. VMs still running are force-stopped and left for `reapOrphans`; a lume that Rick started is killed, which ends its VMs too.
    public func shutdown() async {
        cancelPending()
        let entries = Array(live.values)
        live.removeAll()
        entries.forEach { $0.relay.stop() }
        if let client {
            await Self.within(.seconds(3)) {
                await withTaskGroup(of: Void.self) { group in
                    for entry in entries { group.addTask { try? await client.stop(entry.vm.name, force: true) } }
                }
            }
        }
        server.kill()
    }

    /// Deletes task VMs that no live Rick process owns: what a crash or a quit left behind. Run once at launch. Never starts lume, and never touches kept VMs or a VM another Rick process is running.
    public func reapOrphans() async {
        let config = await settings()
        guard let url = config.lumeBaseURL else { return }
        let client = lumeClient(url)
        guard await client.isUp(), let found = try? await client.list() else { return }
        for vm in found where vm.name.hasPrefix(Self.vmPrefix) && reapable(vm.name, running: vm.isRunning) {
            await retire(vm.name, keep: false, client: client)
        }
        let known = Set(found.map(\.name))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: vms.path)) ?? []
        for name in leftovers where !known.contains(name) && reapable(name, running: false) { removeSetup(name) }
    }

    // MARK: Image

    /// Starts lume and the base image download without waiting for either, so the first task does not sit through them. `status` shows progress.
    public func prepare() {
        Task {
            let config = await settings()
            guard config.enabled else { return }
            do { _ = try await ensureGolden(try await ensureServer(config), config, nil) }
            catch is CancellationError {} catch { imageFailure = error.localizedDescription }
        }
    }

    /// Whether a task can be sent to a VM: the sandbox is on and lume is installed or already serving.
    public func isAvailable() async -> Bool {
        let config = await settings()
        guard config.enabled, let url = config.lumeBaseURL else { return false }
        if Lume.binary() != nil { return true }
        return await lumeClient(url).isUp()
    }

    public func status() async -> SandboxStatus {
        let config = await settings()
        var status = SandboxStatus(enabled: config.enabled, lumeInstalled: Lume.binary() != nil, lumeRunning: false, image: .missing,
                                   running: live.values.map(\.vm.name).sorted(), waiting: waiters.count, kept: [])
        if let failure = imageFailure { status.image = .failed(failure) }
        guard let url = config.lumeBaseURL else { return status }
        let client = lumeClient(url)
        guard await client.isUp() else { return status }
        status.lumeRunning = true
        let found = (try? await client.list()) ?? []
        status.kept = found.map(\.name).filter { $0.hasPrefix(Self.keptPrefix) }.sorted()
        if let base = found.first(where: { $0.name == Self.goldenName(config.image) }) { status.image = base.status == "pulling" ? .downloading(base.downloadProgress) : .ready }
        return status
    }

    /// Deletes a VM that was kept. Only a kept VM can be named.
    public func discardKept(_ name: String) async throws {
        guard name.hasPrefix(Self.keptPrefix) else { throw SandboxError.lume("\(name) is not a kept VM.") }
        guard let url = await settings().lumeBaseURL else { throw SandboxError.lumeURL("") }
        try await lumeClient(url).delete(name)
    }

    /// The command that runs `command` in `vm` as its desktop user through `lume ssh`, which signs in with the image's own password. A caller runs it with a timeout.
    public nonisolated func shellInvocation(_ vm: SandboxVM, command: String, timeoutSeconds: Int) throws -> (executable: String, arguments: [String]) {
        guard let binary = Lume.binary() else { throw SandboxError.lumeMissing }
        return (binary.path, ["ssh", vm.name, "-t", "\(timeoutSeconds)", "--", command])
    }

    // MARK: Boot

    private func boot(_ owner: String, _ config: SandboxConfig, _ update: Update?) async throws -> SandboxVM {
        let client = try await ensureServer(config)
        if let folder = config.sharedFolder, !folder.isEmpty, config.sharedFolderURL == nil { throw SandboxError.sharedFolder(folder) }
        if waiters.count > 0 || used >= limit { await update?("Waiting for a free sandbox slot") }
        try await takeSlot()
        let name = Self.vmPrefix + String(UUID().uuidString.prefix(8)).lowercased()
        var relay: LoopbackRelay?
        do {
            await update?("Preparing the sandbox image")
            let base = try await ensureGolden(client, config, update)
            let token = try Self.makeToken()
            let setup = try writeSetup(name, token: token)
            await update?("Cloning the sandbox image")
            try await client.clone(base, to: name)
            await update?("Starting the sandbox VM")
            try await client.run(name, readOnlyShares: [setup] + (config.sharedFolderURL.map { [$0] } ?? []))
            let address = try await waitForAddress(name, client)
            await update?("Waiting for the VM to finish starting")
            let started = try await LoopbackRelay.start(to: address, guestPort: guestPort)
            relay = started
            let mcp = URL(string: "http://127.0.0.1:\(started.port)/mcp")!
            try await waitForDaemon(GuestEndpoint(url: mcp, token: token), image: config.image)
            if !(try await waitForShell(name, client)) { await update?("The VM does not answer on ssh, so sandbox exec will fail. Its desktop tools still work.") }
            // Stop Everything snapshots `live` and cancels this task in one step, so a cancel that landed during the last await must not publish the VM.
            try Task.checkCancellation()
            let vm = SandboxVM(owner: owner, name: name, address: address, mcpURL: mcp, token: token, sharedFolder: config.sharedFolderURL?.lastPathComponent)
            live[owner] = Entry(vm: vm, relay: started)
            await registry?.attach(vm.mcpServer)
            return vm
        } catch {
            relay?.stop()
            await Task { await retire(name, keep: false, client: client) }.value
            freeSlot()
            throw error
        }
    }

    /// Polls until lume reports an address for the running VM, with a delay that doubles up to 4 seconds. O(boot time / 4 s) requests.
    private func waitForAddress(_ name: String, _ client: LumeClient) async throws -> String {
        let start = ContinuousClock.now
        var delay = Duration.milliseconds(500)
        while ContinuousClock.now - start < Self.bootLimit {
            try Task.checkCancellation()
            if let vm = try await client.get(name) {
                if vm.isRunning, let address = vm.ipAddress, !address.isEmpty, address != "unknown", !address.hasPrefix("0.") { return address }
                // lume answers `stopped` for a moment after it accepts the run request, so a stop only counts once that moment has passed.
                if vm.status == "stopped", ContinuousClock.now - start > .seconds(20) { throw SandboxError.guestUnreachable("The VM stopped while starting. Run `lume logs` to see why.") }
            }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(4))
        }
        throw SandboxError.guestUnreachable("The VM got no network address within \(Self.bootLimit / .seconds(1)) seconds.")
    }

    /// Polls the unauthenticated `/health`, then makes one authenticated call, so a wrong token fails here and not in the middle of a task.
    private func waitForDaemon(_ endpoint: GuestEndpoint, image: String) async throws {
        let start = ContinuousClock.now
        var delay = Duration.seconds(1)
        while !(await endpoint.isServing()) {
            try Task.checkCancellation()
            guard ContinuousClock.now - start < Self.daemonLimit else {
                throw SandboxError.guestUnreachable("Check that \(image) runs cua-spacesd, as ghcr.io/trycua/macos does.")
            }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(5))
        }
        _ = try await endpoint.call("get_screen_size", .object([:]), timeout: 30)
    }

    /// `sandbox exec` runs through `lume ssh`, which refuses a VM until lume's own probe of its port 22 passes (libs/lume/src/Commands/SSH.swift), and that can lag the desktop daemon.
    /// Bounded and soft: a guest without ssh still serves its desktop tools. O(shellLimit / 1 s) requests.
    private func waitForShell(_ name: String, _ client: LumeClient) async throws -> Bool {
        let start = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            if try await client.get(name)?.sshAvailable == true { return true }
            guard ContinuousClock.now - start < Self.shellLimit else { return false }
            try await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: lume

    private func lumeClient(_ url: URL) -> LumeClient {
        if let client, client.baseURL == url { return client }
        let made = LumeClient(baseURL: url)
        client = made
        return made
    }

    /// The client for a lume that answers, starting `lume serve` when it does not. Enabling the sandbox is the consent to start it. O(15 s) at most.
    private func ensureServer(_ config: SandboxConfig) async throws -> LumeClient {
        guard let url = config.lumeBaseURL else { throw SandboxError.lumeURL(config.lumeURL) }
        let client = lumeClient(url)
        if await client.isUp() { return client }
        guard let binary = Lume.binary() else { throw SandboxError.lumeMissing }
        try server.start(binary: binary, port: url.port ?? 7777)
        for _ in 0..<30 {
            try Task.checkCancellation()
            if await client.isUp() { return client }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw SandboxError.lumeUnreachable(url.absoluteString)
    }

    /// One golden VM per image, pulled once and never run: every task VM is an APFS clone of it. Concurrent callers share one download.
    private func ensureGolden(_ client: LumeClient, _ config: SandboxConfig, _ update: Update?) async throws -> String {
        let name = Self.goldenName(config.image), id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                if pulls[name].map(\.cancelled) ?? true { startPull(name, client, config, update) }
                pulls[name]?.waiters[id] = continuation
            }
        } onCancel: { Task { await self.leavePull(name, id) } }
    }

    /// A pull that follows a cancelled one waits for it to finish cleaning up first.
    private func startPull(_ name: String, _ client: LumeClient, _ config: SandboxConfig, _ update: Update?) {
        let prior = pulls[name]?.work
        let work = Task {
            if let prior { _ = await prior.result }
            return try await pullGolden(name, client, config, update)
        }
        pulls[name] = Pull(work: work)
        Task { await self.finishPull(name, work, await work.result) }
    }

    private func finishPull(_ name: String, _ work: Task<String, Error>, _ result: Result<String, Error>) {
        guard let entry = pulls[name], entry.work == work else { return }
        pulls[name] = nil
        switch result {
        case .success: imageFailure = nil
        case .failure(let error) where !(error is CancellationError): imageFailure = error.localizedDescription
        case .failure: break
        }
        entry.waiters.values.forEach { $0.resume(with: result) }
    }

    private func leavePull(_ name: String, _ id: UUID) {
        guard var entry = pulls[name], let continuation = entry.waiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
        if entry.waiters.isEmpty { entry.work.cancel(); entry.cancelled = true }
        pulls[name] = entry
    }

    private func cancelPulls() {
        for (name, var entry) in pulls {
            entry.work.cancel(); entry.cancelled = true
            entry.waiters.values.forEach { $0.resume(throwing: CancellationError()) }
            entry.waiters = [:]
            pulls[name] = entry
        }
    }

    private func pullGolden(_ name: String, _ client: LumeClient, _ config: SandboxConfig, _ update: Update?) async throws -> String {
        let existing = try await client.get(name)
        if let existing {
            // A golden that runs is dirty, and clones of it would carry that state.
            if existing.isRunning { try await client.stop(name, force: true) }
            if existing.status != "pulling" { return name }
        } else {
            let free = (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? Int64) ?? nil
            if let free, free < Self.minimumFreeBytes { throw SandboxError.lowDisk }
            await update?("Downloading the sandbox image")
        }
        do {
            if existing == nil { try await client.pull(config.image, as: name) }
            return try await waitForPull(name, client, update)
        }
        catch is CancellationError {
            await Task { await client.cancelPull(name) }.value
            throw CancellationError()
        }
    }

    /// Polls every 3 seconds. No fixed deadline, because a download's length depends on the network; it ends when the percentage has not moved for ten minutes.
    private func waitForPull(_ name: String, _ client: LumeClient, _ update: Update?) async throws -> String {
        var lastPercent = -1.0, lastMove = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            guard let vm = try await client.get(name) else { throw SandboxError.lume("The image download ended without an image.") }
            guard vm.status == "pulling" else { return name }
            let percent = vm.downloadProgress ?? 0
            if percent != lastPercent {
                if Int(percent) / 5 != Int(max(lastPercent, 0)) / 5 { await update?("Downloading the sandbox image (\(Int(percent))%)") }
                lastPercent = percent; lastMove = .now
            } else if ContinuousClock.now - lastMove > Self.stallLimit {
                throw SandboxError.lume("The image download stalled at \(Int(percent))%. Check the network and try again.")
            }
            try await Task.sleep(for: .seconds(3))
        }
    }

    // MARK: Slots

    private func takeSlot() async throws {
        if used < limit, waiters.isEmpty { used += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: { Task { await self.dropWaiter(id) } }
    }

    /// A freed slot goes to the longest waiter. A lowered limit takes effect here: slots above it are not handed on.
    private func freeSlot() {
        used = max(used - 1, 0)
        while used < limit, !waiters.isEmpty { used += 1; waiters.removeFirst().continuation.resume() }
    }

    private func dropWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) { waiters.remove(at: index).continuation.resume(throwing: CancellationError()) }
    }

    private func cancelPending() {
        booting.values.forEach { $0.cancel() }
        cancelPulls()
        let queued = waiters
        waiters.removeAll()
        queued.forEach { $0.continuation.resume(throwing: SandboxError.stopped) }
    }

    // MARK: Cleanup

    private func retire(_ name: String, keep: Bool, client: LumeClient) async {
        await Self.retire(name, keep: keep, client: client, directory: directory)
    }

    /// Stops the VM, then renames it (kept) or deletes it. Each step is tried even if the one before failed, because a half-built clone may not run. Failures are logged; the reaper retries them.
    private static func retire(_ name: String, keep: Bool, client: LumeClient, directory: URL) async {
        try? await client.stop(name, force: !keep)
        do {
            if keep { try await client.rename(name, to: keptPrefix + name.dropFirst(vmPrefix.count)) }
            else { try await client.delete(name) }
        } catch SandboxError.lume(let message) where message.contains("not found") {
        } catch { RickLog.error("Sandbox could not \(keep ? "keep" : "delete") \(name): \(error.localizedDescription)") }
        try? FileManager.default.removeItem(at: directory.appending(path: "vms/\(name)"))
    }

    private var vms: URL { directory.appending(path: "vms", directoryHint: .isDirectory) }

    private func removeSetup(_ name: String) { try? FileManager.default.removeItem(at: vms.appending(path: name)) }

    /// A VM whose owner file names a process is reapable only when that process is provably gone: no process has the pid, or the one that has it started at another time (the pid was reused).
    /// A VM with no readable owner is reapable only when it is stopped and has sat untouched for `unownedAge`. Our own pid counts as live, so a VM still booting is never reaped.
    private func reapable(_ name: String, running: Bool) -> Bool {
        let folder = vms.appending(path: name)
        let fields = (try? String(contentsOf: folder.appending(path: "owner.pid"), encoding: .utf8))?.split(separator: " ").compactMap { Int($0) } ?? []
        if fields.count == 2, fields[1] != 0 { return Self.startTime(of: pid_t(fields[0])) != fields[1] }
        guard !running else { return false }
        let touched = (try? FileManager.default.attributesOfItem(atPath: folder.path)[.modificationDate] as? Date) ?? .distantPast
        return Date.now.timeIntervalSince(touched) > Self.unownedAge
    }

    /// When a process started, in epoch seconds, or nil when no process has the pid.
    private static func startTime(of pid: pid_t) -> Int? {
        var info = proc_bsdinfo()
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == Int32(MemoryLayout<proc_bsdinfo>.size) ? Int(info.pbi_start_tvsec) : nil
    }

    /// The folder lume mounts at `/Volumes/My Shared Files/setup` with `env-token` in it, which the image's launcher installs as cua-spacesd's token before it serves
    /// (libs/images/macos/files/start-spacesd.sh). Owner-only on the host and shared read-only.
    private func writeSetup(_ name: String, token: String) throws -> URL {
        let fileManager = FileManager.default
        let owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        let setup = vms.appending(path: "\(name)/setup", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: owner)
        try fileManager.createDirectory(at: setup, withIntermediateDirectories: true, attributes: owner)
        try Data("\(getpid()) \(Self.startTime(of: getpid()) ?? 0)".utf8).write(to: setup.deletingLastPathComponent().appending(path: "owner.pid"))
        guard fileManager.createFile(atPath: setup.appending(path: "env-token").path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw SandboxError.lume("could not write the VM's access token")
        }
        return setup
    }

    private static func makeToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw SandboxError.lume("could not make an access token") }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// `rick-golden-` and 12 hex digits of the image reference's hash: a colon in a reference would be rewritten by lume, and a changed image gets its own golden.
    static func goldenName(_ image: String) -> String {
        goldenPrefix + SHA256.hash(data: Data(image.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Runs `work` and returns when it ends or `limit` passes, whichever is first; the work is cancelled at the limit.
    private static func within(_ limit: Duration, _ work: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask(operation: work)
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }
}
