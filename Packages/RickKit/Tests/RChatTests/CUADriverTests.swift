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

@Test func driverIntegrityRejectsTamperedExecutable() throws {
    let folder = try testFolder(); defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("driver")
    let data = Data("original".utf8)
    try data.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    let package = CUADriverPackage(executable: file, bundleID: "com.fixture", sha256: driverHash(data))
    try package.verify()
    try Data("tampered".utf8).write(to: file)
    #expect(throws: SoftFailure.self) { try package.verify() }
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
