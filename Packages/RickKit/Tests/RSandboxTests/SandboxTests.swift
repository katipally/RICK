import Foundation
import os
import Testing
@testable import RHome
@testable import RSandbox

private final class Phases: Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// A SandboxManager wired to a fake lume and a fake guest, both on loopback. The VM's address is 127.0.0.1 and its daemon port is the fake guest's.
private struct Rig {
    let guest: FakeGuest, lume: FakeLume, directory: URL, image = "ghcr.io/trycua/macos:26"
    let manager: SandboxManager

    init(maxVMs: Int = 2, keep: Bool = false) throws {
        guest = try FakeGuest(); lume = try FakeLume(guest: guest)
        directory = FileManager.default.temporaryDirectory.appending(path: "rick-sandbox-\(UUID().uuidString)")
        var config = SandboxConfig()
        config.enabled = true; config.image = image; config.maxVMs = maxVMs; config.keepVMs = keep; config.sharedFolder = nil
        config.lumeURL = lume.url.absoluteString
        let fixed = config
        manager = SandboxManager(directory: directory, registry: nil, guestPort: guest.port) { fixed }
        lume.add(SandboxManager.goldenName(image))
    }

    func teardown() { guest.stop(); lume.stop(); try? FileManager.default.removeItem(at: directory) }
    var taskVMs: [String] { lume.vms.keys.filter { $0.hasPrefix("rick-vm-") }.sorted() }
    var keptVMs: [String] { lume.vms.keys.filter { $0.hasPrefix("rick-kept-") }.sorted() }

    func eventually(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<200 { if condition() { return }; try? await Task.sleep(for: .milliseconds(50)) }
        Issue.record("Timed out waiting for \(what)")
    }
}

@Test func vmLifecycleClonesBootsRelaysWithTheBearerTokenAndDeletes() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    rig.lume.configure(startingPolls: 1)
    let phases = Phases()
    let vm = try await rig.manager.acquire(for: "task-1") { phases.add($0) }

    #expect(phases.all == ["Preparing the sandbox image", "Cloning the sandbox image", "Starting the sandbox VM", "Waiting for the VM to finish starting"])
    #expect(vm.name.hasPrefix("rick-vm-") && vm.address == "127.0.0.1")
    #expect(vm.mcpURL.host() == "127.0.0.1" && vm.mcpURL.port != Int(rig.guest.port) && vm.mcpURL.path() == "/mcp")
    #expect(await rig.manager.current(for: "task-1") == vm)
    #expect(try await rig.manager.acquire(for: "task-1") == vm)

    let golden = SandboxManager.goldenName(rig.image)
    #expect(rig.lume.log.contains("POST /lume/vms/clone"))
    #expect(rig.lume.vms[golden]?.status == "stopped")
    let run = try #require(rig.lume.runBodies.first)
    #expect(run["noDisplay"] as? Bool == true && run["vnc"] as? String == "disabled" && run["clipboard"] as? Bool == false)
    let shares = try #require(run["sharedDirectories"] as? [[String: Any]])
    #expect(shares.count == 1 && shares[0]["readOnly"] as? Bool == true && (shares[0]["hostPath"] as? String)?.hasSuffix("/\(vm.name)/setup") == true)

    #expect(rig.guest.token.count == 64 && vm.mcpServer.headers["Authorization"] == "Bearer \(rig.guest.token)")
    #expect(try await vm.screenshot() == FakeGuest.png)
    #expect(rig.guest.calls == ["get_screen_size", "get_desktop_state"])
    #expect(Set(rig.guest.authorizations) == ["Bearer \(rig.guest.token)"])
    await rig.eventually("the MCP sessions to close") { rig.guest.closedSessions == 2 }

    let wrong = GuestEndpoint(url: vm.mcpURL, token: "wrong")
    #expect(await wrong.isServing())
    await #expect(throws: SandboxError.guestUnreachable("The daemon refused the token.")) { _ = try await wrong.call("get_screen_size", .object([:])) }

    await rig.manager.release(vm)
    #expect(rig.taskVMs.isEmpty)
    #expect(rig.lume.log.contains { $0.hasPrefix("POST /lume/vms/\(vm.name)/stop") && $0.hasSuffix("force=true") })
    #expect(rig.lume.log.contains("DELETE /lume/vms/\(vm.name)"))
    #expect(!FileManager.default.fileExists(atPath: rig.directory.appending(path: "vms/\(vm.name)").path))
    #expect(await rig.manager.current(for: "task-1") == nil)
}

@Test func relayStopsWithTheVm() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    let vm = try await rig.manager.acquire(for: "t")
    #expect(await GuestEndpoint(url: vm.mcpURL, token: "x").isServing())
    await rig.manager.release(vm)
    #expect(await !GuestEndpoint(url: vm.mcpURL, token: "x").isServing())
}

@Test func keptVmIsStoppedGentlyRenamedAndDiscardable() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    let vm = try await rig.manager.acquire(for: "t")
    await rig.manager.release(vm, keep: true)
    #expect(rig.taskVMs.isEmpty)
    let kept = try #require(rig.keptVMs.first)
    #expect(kept == "rick-kept-" + vm.name.dropFirst("rick-vm-".count))
    #expect(rig.lume.log.contains { $0.hasPrefix("POST /lume/vms/\(vm.name)/stop") && $0.hasSuffix("force=false") })
    #expect(await rig.manager.status().kept == [kept])
    await #expect(throws: SandboxError.lume("\(vm.name) is not a kept VM.")) { try await rig.manager.discardKept(vm.name) }
    try await rig.manager.discardKept(kept)
    #expect(rig.keptVMs.isEmpty)
}

@Test func stopEverythingDeletesRunningVmsAndFreesTheirSlots() async throws {
    let rig = try Rig(maxVMs: 1); defer { rig.teardown() }
    let first = try await rig.manager.acquire(for: "a")
    await rig.manager.stopAll()
    #expect(rig.taskVMs.isEmpty && rig.lume.log.contains("DELETE /lume/vms/\(first.name)"))
    #expect(await rig.manager.current(for: "a") == nil)
    let second = try await rig.manager.acquire(for: "b")
    #expect(second.name != first.name)
    await rig.manager.release(second)
}

@Test func stopEverythingDuringBootKillsTheHalfBuiltVm() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    rig.guest.serving = false
    let boot = Task { try await rig.manager.acquire(for: "t") }
    await rig.eventually("the VM to be started") { rig.lume.runBodies.count == 1 }
    await rig.manager.stopAll()
    await #expect(throws: CancellationError.self) { _ = try await boot.value }
    await rig.eventually("the half-built VM to be deleted") { rig.taskVMs.isEmpty }
    #expect(await rig.manager.current(for: "t") == nil)
}

@Test func cancellingTheCallerDeletesTheVmItWasBooting() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    rig.guest.serving = false
    let boot = Task { try await rig.manager.acquire(for: "t") }
    await rig.eventually("the VM to be started") { rig.lume.runBodies.count == 1 }
    boot.cancel()
    await #expect(throws: CancellationError.self) { _ = try await boot.value }
    await rig.eventually("the half-built VM to be deleted") { rig.taskVMs.isEmpty }
}

@Test func aFullHostIsReportedAndLeavesNothingBehind() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    rig.lume.configure(runRefusal: (409, "Only 2 macOS VMs can run at once."))
    await #expect(throws: SandboxError.hostFull("Only 2 macOS VMs can run at once.")) { _ = try await rig.manager.acquire(for: "t") }
    #expect(rig.taskVMs.isEmpty)
    #expect(await rig.manager.status().running.isEmpty)
}

@Test func aThirdTaskQueuesUntilASlotFrees() async throws {
    let rig = try Rig(maxVMs: 1); defer { rig.teardown() }
    let first = try await rig.manager.acquire(for: "a")
    let phases = Phases()
    let second = Task { try await rig.manager.acquire(for: "b") { phases.add($0) } }
    await rig.eventually("the second task to queue") { phases.all == ["Waiting for a free sandbox slot"] }
    #expect(await rig.manager.status().waiting == 1 && rig.taskVMs == [first.name])
    await rig.manager.release(first)
    let vm = try await second.value
    #expect(rig.taskVMs == [vm.name])
    await rig.manager.release(vm)
}

@Test func theVmIsHandedOutOnlyOnceLumeSeesSshAnswer() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    rig.lume.configure(sshReplies: [false, nil, false])
    let phases = Phases()
    let vm = try await rig.manager.acquire(for: "t") { phases.add($0) }
    #expect(rig.lume.sshAnswers.last == true && rig.lume.sshAnswers.count >= 4)
    #expect(!phases.all.contains { $0.contains("ssh") })
    await rig.manager.release(vm)
}

@Test func orphanReaperSparesVmsALiveRickOwnsAndTakesDeadOnes() async throws {
    let rig = try Rig(); defer { rig.teardown() }
    let live = try await rig.manager.acquire(for: "t")
    rig.lume.add("rick-vm-deadbeef"); rig.lume.add("rick-kept-cafe0000")
    let dead = rig.directory.appending(path: "vms/rick-vm-deadbeef")
    try FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
    try Data("999999 1700000000".utf8).write(to: dead.appending(path: "owner.pid"))
    await rig.manager.reapOrphans()
    #expect(rig.taskVMs == [live.name] && rig.keptVMs == ["rick-kept-cafe0000"])
    #expect(!FileManager.default.fileExists(atPath: dead.path))
    await rig.manager.release(live)
}

@Test(.enabled(if: Lume.binary() == nil)) func withoutLumeTheSandboxSaysSoAndNothingStarts() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "rick-sandbox-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = SandboxConfig()
    config.enabled = true; config.lumeURL = "http://127.0.0.1:9"; config.sharedFolder = nil
    let fixed = config
    let manager = SandboxManager(directory: directory) { fixed }
    #expect(await !manager.isAvailable())
    await #expect(throws: SandboxError.lumeMissing) { _ = try await manager.acquire(for: "t") }
    let status = await manager.status()
    #expect(!status.lumeInstalled && !status.lumeRunning && status.summary.contains("lume: not installed."))
    #expect(throws: SandboxError.lumeMissing) { try manager.shellInvocation(SandboxVM(owner: "t", name: "n", address: "a", mcpURL: URL(string: "http://127.0.0.1:1/mcp")!, token: "", sharedFolder: nil), command: "ls", timeoutSeconds: 5) }
    #expect(SandboxError.lumeMissing.errorDescription?.contains("not installed") == true)
}

@Test func aDisabledOrNonLoopbackSandboxNeverReachesLume() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "rick-sandbox-\(UUID().uuidString)")
    var config = SandboxConfig()
    config.enabled = false; config.sharedFolder = nil
    let off = config
    config.enabled = true; config.lumeURL = "http://example.com:7777"
    let remote = config
    await #expect(throws: SandboxError.disabled) { _ = try await SandboxManager(directory: directory) { off }.acquire(for: "t") }
    await #expect(throws: SandboxError.lumeURL("http://example.com:7777")) { _ = try await SandboxManager(directory: directory) { remote }.acquire(for: "t") }
    #expect(await !SandboxManager(directory: directory) { remote }.isAvailable())
}

// MARK: LumeClient against lume's real response shapes

@Test func lumeClientDecodesRealBodiesAndMapsRefusals() async throws {
    let guest = try FakeGuest(), lume = try FakeLume(guest: guest)
    defer { guest.stop(); lume.stop() }
    lume.add("base"); lume.add("up", status: "running")
    let client = LumeClient(baseURL: lume.url)
    #expect(await client.isUp())
    let host = try await client.hostStatus()
    #expect(host.maxVMs == 2 && host.availableSlots == 1 && host.vmCount == 1 && host.version == "0.3.9")
    let all = try await client.list()
    #expect(all.map(\.name) == ["base", "up"] && all[0].ipAddress == nil && all[0].sshAvailable == nil && !all[0].isRunning)
    #expect(try await client.get("nope") == nil)
    await #expect(throws: SandboxError.lume("Virtual machine not found: nope")) { try await client.clone("nope", to: "x") }
    try await client.clone("base", to: "copy")
    await #expect(throws: SandboxError.lume("Virtual machine already exists: copy")) { try await client.clone("base", to: "copy") }
    lume.configure(runRefusal: (409, "full"))
    await #expect(throws: SandboxError.hostFull("full")) { try await client.run("copy", readOnlyShares: []) }
}

@Test func lumeClientReadsAPullingBodyAndRetriesTheSpuriousInvalidBody() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: [FakeRequest]())
    let server = try FakeHTTPServer { request in
        if request.path == "/lume/vms/golden" { return .json(200, ["name": "golden", "status": "pulling", "downloadProgress": 42.5, "downloadedBytes": 1, "totalBytes": 2, "bytesPerSecond": 3]) }
        let attempt = attempts.withLock { $0.append(request); return $0.count }
        return attempt == 1 ? .json(400, ["message": "Invalid request body"]) : .json(202, ["message": "Pull started"])
    }
    defer { server.stop() }
    let client = LumeClient(baseURL: server.url)
    let pulling = try #require(try await client.get("golden"))
    #expect(pulling.status == "pulling" && pulling.downloadProgress == 42.5 && pulling.ipAddress == nil)
    try await client.pull("ghcr.io/trycua/macos:26", as: "golden")
    let sent = attempts.withLock { $0 }.map(\.json)
    #expect(sent.count == 2 && sent[1]["image"] as? String == "macos:26" && sent[1]["registry"] as? String == "ghcr.io" && sent[1]["organization"] as? String == "trycua" && sent[1]["name"] as? String == "golden")
}

@Test func lumeClientReportsAnUnreachableServer() async throws {
    let server = try FakeHTTPServer { _ in .empty(200) }
    let url = server.url
    server.stop()
    try await Task.sleep(for: .milliseconds(100))
    let client = LumeClient(baseURL: url)
    #expect(await !client.isUp())
    await #expect(throws: SandboxError.lumeUnreachable(url.absoluteString)) { _ = try await client.list() }
}
