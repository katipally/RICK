import Darwin
import Foundation
import RHome
import Testing
@testable import REngine
@testable import REngineWire

private func mode(_ path: String) -> mode_t { var info = stat(); stat(path, &info); return info.st_mode & 0o777 }

@Test @MainActor func theSocketIsOwnerOnlyInAnOwnerOnlyFolder() async throws {
    let rig = try Rig()
    #expect(mode(rig.path) == 0o600)
    #expect(mode(URL(fileURLWithPath: rig.path).deletingLastPathComponent().path) == 0o700)
    #expect(try String(contentsOf: rig.home.run.appendingPathComponent("endpoint"), encoding: .utf8) == rig.path)
    await rig.stop()
    #expect(!FileManager.default.fileExists(atPath: rig.path))
}

@Test @MainActor func aStaleSocketFileIsReplacedButALiveEngineIsNeverTakenOver() async throws {
    let first = try Rig(start: false)
    try FileManager.default.createDirectory(at: first.home.run, withIntermediateDirectories: true)
    var addr = try Posix.address(first.path)
    let fd = try Posix.socket()
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    Darwin.close(fd) // a crashed engine leaves exactly this behind
    #expect(FileManager.default.fileExists(atPath: first.path))
    try first.server.start()
    let client = try await EngineClient.connect(path: first.path, name: "test")
    #expect(client.info.pid == ProcessInfo.processInfo.processIdentifier)
    let second = EngineServer(location: first.location, policy: .denyAll, backend: first.engine)
    #expect(throws: EngineError.self) { try second.start() }
    _ = try await EngineClient.connect(path: first.path, name: "still alive")
    await first.stop()
}

@Test @MainActor func aFileThatIsNotASocketIsLeftAlone() async throws {
    let rig = try Rig(start: false)
    try FileManager.default.createDirectory(at: rig.home.run, withIntermediateDirectories: true)
    try "mine".write(toFile: rig.path, atomically: true, encoding: .utf8)
    #expect(throws: EngineError.self) { try rig.server.start() }
    #expect(try String(contentsOfFile: rig.path, encoding: .utf8) == "mine")
    await rig.stop()
}

@Test @MainActor func aHomeTooLongForASocketPathFallsBackAndClientsFindItThroughTheEndpointFile() async throws {
    let short = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fb" + UUID().uuidString.prefix(6), isDirectory: true)
    try FileManager.default.createDirectory(at: short, withIntermediateDirectories: true)
    let long = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(String(repeating: "deep-home-folder/", count: 6) + "rk", isDirectory: true)
    #expect(long.appendingPathComponent("run/rick.sock").path.utf8.count > 103)
    let rig = try Rig(root: long, fallback: short)
    #expect(rig.path == short.appendingPathComponent("rick-\(getuid()).sock").path)
    #expect(SocketLocation.discover(home: rig.home) == rig.path)
    let client = try await EngineClient.connect(path: SocketLocation.discover(home: rig.home), name: "test")
    #expect(client.info.version == "dev")
    await rig.stop()
    try? FileManager.default.removeItem(at: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deep-home-folder"))
    try? FileManager.default.removeItem(at: short)
}

@Test func aPathNoFallbackCanHoldIsRefusedInsteadOfTruncated() throws {
    let tooLong = URL(fileURLWithPath: "/" + String(repeating: "a", count: 120), isDirectory: true)
    #expect(throws: EngineError.self) { try SocketLocation.resolve(home: RickHome(root: tooLong), fallbackDirectory: tooLong) }
    #expect(throws: SocketError.self) { try Posix.address("/" + String(repeating: "a", count: 110)) }
}

@Test func noEngineMeansUnreachableNotACrash() async {
    await #expect(throws: ClientError.unreachable("No engine socket at /nonexistent/rick.sock.")) { try await EngineClient.connect(path: "/nonexistent/rick.sock", name: "test") }
}

@Test func aConnectionThatCannotKeepUpIsClosedInsteadOfBufferingWithoutBound() throws {
    signal(SIGPIPE, SIG_IGN)
    var pair: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let connection = Connection(fd: pair[0], outboundCap: 1000)
    connection.start(onLine: { _ in }, onClose: {})
    #expect(!connection.send(Data(count: 2000)))
    #expect(!connection.send(Data(count: 1)))
    Darwin.close(pair[1])
}

@Test func theLoginItemJobIsJudgedFromWhatLaunchdSaysNotFromRegistration() {
    #expect(LaunchdJob.parse("Could not find service \"com.katipally.rick.engine\" in domain for user gui: 501") == .notLoaded)
    #expect(LaunchdJob.parse("") == .notLoaded)
    #expect(LaunchdJob.parse("com.katipally.rick.engine = {\n\tstate = running\n\tpid = 4242\n\truns = 1\n}") == .running(pid: 4242))
    #expect(LaunchdJob.parse("com.katipally.rick.engine = {\n\tstate = not running\n\truns = 0\n}") == .neverRan)
    #expect(LaunchdJob.parse("x = {\n\tstate = not running\n\truns = 1\n\tlast exit code = 0\n}") == .exitedCleanly)
    #expect(LaunchdJob.parse("x = {\n\tstate = not running\n\truns = 2\n\tlast exit code = 78\n}") == .failed(code: 78))
    #expect(LaunchdJob.parse("x = {\n\truns = 1\n\tlast terminating signal = Killed: 9\n\tspawn failed OS_REASON_CODESIGNING | Launch Constraint Violation\n}") == .killed(reason: "OS_REASON_CODESIGNING"))
    #expect(LaunchdJob.parse("x = {\n\truns = 1\n\tlast terminating signal = Killed: 9\n}") == .killed(reason: "Killed: 9"))
    #expect(!LaunchdJob.killed(reason: "x").isHealthy && LaunchdJob.running(pid: 1).isHealthy && !LaunchdJob.neverRan.isHealthy)
}

@Test func aClientWithAHomeTooLongForTheDefaultPathLooksWhereTheServerFellBackTo() {
    let long = RickHome(root: URL(fileURLWithPath: "/" + String(repeating: "h", count: 120), isDirectory: true))
    let tmp = URL(fileURLWithPath: "/tmp/x", isDirectory: true)
    #expect(SocketLocation.discover(home: long, fallbackDirectory: tmp) == "/tmp/x/rick-\(getuid()).sock")
}
