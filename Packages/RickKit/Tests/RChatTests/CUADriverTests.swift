import CryptoKit
import CoreGraphics
import ApplicationServices
import Foundation
import Testing
@testable import RChat

private func driverHash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
private func testFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

@Test func embeddedDriverChecksRealHostIdentityAndRejectsAdvisoryLabels() throws {
    let result: JSONValue = .object(["structuredContent": .object(["checks": .array([.object([
        "name": .string("bundle_identity"), "status": .string("pass"), "data": .object([
            "bundle_identifier": .string("com.fixture"), "identity_source": .string("parent_application"), "parent_process_id": .number(123)
        ])])])])])
    try EmbeddedCUADriver.validateIdentity(result, bundleID: "com.fixture", hostPID: 123)
    #expect(throws: SoftFailure.self) { try EmbeddedCUADriver.validateIdentity(result, bundleID: "com.attacker", hostPID: 123) }
    #expect(throws: SoftFailure.self) { try EmbeddedCUADriver.validateIdentity(result, bundleID: "com.fixture", hostPID: 999) }
    #expect(throws: SoftFailure.self) { try EmbeddedCUADriver.validateIdentity(.object([:]), bundleID: "com.fixture", hostPID: 123) }
}

@Test func driverEnvironmentDisablesTelemetryAndDoesNotInheritPrivilegeOverrides() {
    let environment = EmbeddedCUADriver.environment(bundleID: "com.fixture", home: URL(fileURLWithPath: "/tmp/private-state"))
    #expect(environment["CUA_DRIVER_PERMISSION_MODE"] == "standard")
    #expect(environment["DO_NOT_TRACK"] == "1")
    #expect(environment["CUA_DRIVER_DANGEROUSLY_BYPASS_APPROVALS"] == nil)
    #expect(environment["DYLD_INSERT_LIBRARIES"] == nil)
    #expect(environment["CUA_DRIVER_RS_UPDATE_CHECK"] == "false")
}

private func driverFile(_ data: Data) throws -> (folder: URL, package: CUADriverPackage) {
    let folder = try testFolder()
    let file = folder.appendingPathComponent("driver")
    try data.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    return (folder, CUADriverPackage(executable: file, bundleID: "com.fixture", sha256: driverHash(data)))
}

@Test func verifiedDriverCopyIsPrivateExactAndReusedWithoutRereadingTheSource() throws {
    let data = Data("original".utf8)
    let (folder, package) = try driverFile(data); defer { try? FileManager.default.removeItem(at: folder) }
    let copies = VerifiedDriverCopies(); defer { copies.removeAll() }
    let first = try copies.executable(for: package)
    #expect(try Data(contentsOf: first) == data)
    #expect(try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? Int == 0o700)
    try Data("source replaced after verification".utf8).write(to: package.executable)
    #expect(try copies.executable(for: package) == first)
}

@Test func changedDriverCopyIsReplacedEvenWhenItsModificationTimeIsRestored() throws {
    let data = Data("original".utf8)
    let (folder, package) = try driverFile(data); defer { try? FileManager.default.removeItem(at: folder) }
    let copies = VerifiedDriverCopies(); defer { copies.removeAll() }
    let first = try copies.executable(for: package)
    let mtime = try #require(FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date)
    try Data("tampered".utf8).write(to: first)
    try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: first.path)
    let second = try copies.executable(for: package)
    #expect(second != first)
    #expect(try Data(contentsOf: second) == data)
    #expect(!FileManager.default.fileExists(atPath: first.path))
}

@Test func tamperedOrInvalidDriverSourceIsRejected() throws {
    let (folder, package) = try driverFile(Data("original".utf8)); defer { try? FileManager.default.removeItem(at: folder) }
    try Data("tampered".utf8).write(to: package.executable)
    let copies = VerifiedDriverCopies(); defer { copies.removeAll() }
    #expect(throws: SoftFailure.self) { try copies.executable(for: package) }
    let invalid = CUADriverPackage(executable: package.executable, bundleID: "com.fixture", sha256: "short")
    #expect(throws: SoftFailure.self) { try copies.executable(for: invalid) }
    let missing = CUADriverPackage(executable: folder.appendingPathComponent("absent"), bundleID: "com.fixture", sha256: String(repeating: "0", count: 64))
    #expect(throws: SoftFailure.self) { try copies.executable(for: missing) }
}

@Test func largeDriverIsHashedAndCopiedOncePerDigest() throws {
    var data = Data(count: 37_000_000)
    data.withUnsafeMutableBytes { for index in 0..<$0.count { $0[index] = UInt8(truncatingIfNeeded: index &* 31) } }
    let (folder, package) = try driverFile(data); defer { try? FileManager.default.removeItem(at: folder) }
    let copies = VerifiedDriverCopies(); defer { copies.removeAll() }
    let clock = ContinuousClock()
    var first = URL(fileURLWithPath: "/")
    let miss = try clock.measure { first = try copies.executable(for: package) }
    var second = URL(fileURLWithPath: "/")
    let hit = try clock.measure { second = try copies.executable(for: package) }
    print("driver copy, 37 MB: miss \(miss), hit \(hit)")
    #expect(first == second)
    #expect(hit < miss)
}

// This fixture owns no native app, permission grant, screen image, or host input. It exercises
// real Process/MCP lifecycles and echoes the exact host PID required by the production handshake.
private let driverFixture = #"""
#!/usr/bin/python3
import sys, os, json, socket, signal, time
root = os.path.dirname(__file__)
with open(os.path.join(root, 'pids'), 'a') as f: f.write(str(os.getpid()) + '\n')
if sys.argv[1] == 'serve':
    path = sys.argv[sys.argv.index('--socket') + 1]
    sock = socket.socket(socket.AF_UNIX); sock.bind(path); sock.listen(1)
    while True: time.sleep(1)
else:
    for line in sys.stdin:
        message = json.loads(line)
        if 'id' not in message: continue
        method = message['method']; params = message.get('params', {})
        if method == 'initialize': result = {'protocolVersion': params['protocolVersion'], 'capabilities': {}}
        elif method == 'tools/call':
            name = params['name']
            with open(os.path.join(root, 'calls'), 'a') as f: f.write(name + '\n')
            if name == 'health_report':
                data = {'bundle_identifier':os.environ['CUA_DRIVER_HOST_BUNDLE_ID'], 'identity_source':'parent_application', 'parent_process_id':os.getppid()}
                result = {'structuredContent': {'checks':[{'name':'bundle_identity','status':'pass','data':data}]}}
            elif name == 'check_permissions': result = {'structuredContent': {'source':{'attribution':'host'},'accessibility':False,'screen_recording':False}}
            else: result = {'structuredContent': {'windows':[]}}
        else: result = {}
        print(json.dumps({'jsonrpc':'2.0','id':message['id'],'result':result}), flush=True)
"""#

@Test func embeddedDriverUsesDirectChildrenAndReapsThemOnClose() async throws {
    let folder = try testFolder(); defer { try? FileManager.default.removeItem(at: folder) }
    let binary = folder.appendingPathComponent("driver")
    let literal = JSONValue.string(folder.path).json.replacingOccurrences(of: "\\/", with: "/")
    let script = driverFixture.replacingOccurrences(of: "root = os.path.dirname(__file__)", with: "root = " + literal)
    let data = Data(script.utf8)
    try data.write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let driver = EmbeddedCUADriver(package: CUADriverPackage(executable: binary, bundleID: "com.fixture", sha256: driverHash(data)))
    do { _ = try await driver.call("shell", [:]); Issue.record("Raw tool access must be refused") }
    catch { #expect(error.localizedDescription.contains("not exposed")) }
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("pids").path))
    let result = try await driver.call("list_windows", [:])
    #expect(result["structuredContent"]?["windows"] == .array([]))
    await driver.close()
    let pids = try String(contentsOf: folder.appendingPathComponent("pids"), encoding: .utf8).split(separator: "\n").compactMap { Int32($0) }
    #expect(pids.count == 2)
    for _ in 0..<60 {
        if pids.allSatisfy({ kill($0, 0) != 0 }) { break }
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(pids.allSatisfy { kill($0, 0) != 0 })
    do { _ = try await driver.call("list_windows", [:]); Issue.record("Closed driver must not restart") }
    catch { #expect(error.localizedDescription.contains("session ended")) }
}

@Test @MainActor func backgroundRequestsBindClicksToCaptureAndNeverRequestForegroundDelivery() throws {
    let context = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let observation = DesktopObservation(window: DesktopWindow(id: 42, bundleID: "com.fixture", pid: 123,
        title: "Fixture", frame: CGRect(x: -1000, y: 200, width: 400, height: 200)), image: context.makeImage()!)
    let click = try CUADesktopDriver.request(.init(operation: .click, x: 15, y: 30), observation: observation, captureID: "capture-1", sessionID: "session-1")
    #expect(click.tool == "click")
    #expect(click.arguments["capture_id"] == .string("capture-1"))
    #expect(click.arguments["delivery_mode"] == .string("background"))
    #expect(click.arguments["target"]?["window_id"] == .number(42))
    let key = try CUADesktopDriver.request(.init(operation: .key, text: "CMD+SHIFT+L"), observation: observation, captureID: "c", sessionID: "s")
    #expect(key.arguments["key"] == .string("l"))
    #expect(key.arguments["modifiers"] == .array([.string("cmd"), .string("shift")]))
    #expect(throws: SoftFailure.self) {
        try CUADesktopDriver.requireSuccess(.object(["structuredContent": .object(["actual_delivery": .string("foreground")])]))
    }
    #expect(throws: SoftFailure.self) {
        try CUADesktopDriver.requireSuccess(.object(["isError": .bool(true)]))
    }
}

@Test func backgroundKeyboardRefusesSecureAndUnknownTargets() {
    let secure = UINode(role: kAXTextFieldRole, subrole: kAXSecureTextFieldSubrole)
    let field = UINode(role: kAXTextFieldRole)
    #expect(!CUADesktopDriver.safeKeyboardTarget(focused: nil, underPoint: nil))
    #expect(!CUADesktopDriver.safeKeyboardTarget(focused: secure, underPoint: nil))
    #expect(!CUADesktopDriver.safeKeyboardTarget(focused: nil, underPoint: [field, secure]))
    #expect(!CUADesktopDriver.safeKeyboardTarget(focused: nil, underPoint: [UINode(role: kAXGroupRole)]))
    #expect(CUADesktopDriver.safeKeyboardTarget(focused: field, underPoint: nil))
    #expect(CUADesktopDriver.safeKeyboardTarget(focused: nil, underPoint: [field]))
}

@Test func onlyMacDesktopDriverPostsToTheGlobalHIDTap() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var posting: [String] = []
    for case let file as URL in files where file.pathExtension == "swift" {
        if try String(contentsOf: file, encoding: .utf8).contains(".cghidEventTap") { posting.append(file.lastPathComponent) }
    }
    #expect(posting == ["MacDesktopDriver.swift"])
}

@Test func copiesLeftByDeadProcessesAreSweptAndNothingElseInTheFolderIs() throws {
    let root = try testFolder(); defer { try? FileManager.default.removeItem(at: root) }
    let files = FileManager.default
    for name in ["rick-cua-bin-111-A", "rick-cua-bin-222-B", "rick-cua-bin-OLD-FORMAT", "rick-cua-333", "rick-cua-bin", "not-rick-cua-bin-111-C"] {
        try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    try Data().write(to: root.appendingPathComponent("rick-cua-bin-111-file"))
    try files.createSymbolicLink(at: root.appendingPathComponent("rick-cua-bin-111-link"), withDestinationURL: root.appendingPathComponent("rick-cua-333"))
    VerifiedDriverCopies.sweepStale(in: root, alive: { $0 == 222 })
    #expect(try files.contentsOfDirectory(atPath: root.path).sorted() == ["not-rick-cua-bin-111-C", "rick-cua-333", "rick-cua-bin", "rick-cua-bin-111-file", "rick-cua-bin-111-link", "rick-cua-bin-222-B"])
    VerifiedDriverCopies.sweepStale(in: root.appendingPathComponent("missing"))
}

@Test func aDriverCopyIsNamedForItsOwnerSoNoOtherRickSweepsItWhileItLives() throws {
    let (folder, package) = try driverFile(Data("owned".utf8)); defer { try? FileManager.default.removeItem(at: folder) }
    let copies = VerifiedDriverCopies(); defer { copies.removeAll() }
    let copy = try copies.executable(for: package)
    #expect(copy.deletingLastPathComponent().lastPathComponent.hasPrefix("rick-cua-bin-\(getpid())-"))
    VerifiedDriverCopies.sweepStale(in: copy.deletingLastPathComponent().deletingLastPathComponent())
    #expect(FileManager.default.fileExists(atPath: copy.path))
}
