import Foundation
import CoreImage
import os
import RChat
import RCore
import RHome
import RStore
import Testing
@testable import RCLI
@testable import REngine

private actor FakeEngine: EngineBackend {
    private(set) var ops: [Op] = []
    private var awakeSince: Date?
    func info() async -> EngineInfo { EngineInfo(pid: 1, version: "t", startedAt: .now, running: 0, peers: "test") }
    func subscribe(task: TaskID?, since: UInt64) async throws -> EventSubscription { throw EngineError(.unsupported, "none") }
    func perform(_ op: Op) async throws -> Payload {
        ops.append(op)
        switch op {
        case .stayAwake(.on): awakeSince = awakeSince ?? Date(timeIntervalSince1970: 1_000); return .awake(since: awakeSince)
        case .stayAwake(.off): awakeSince = nil; return .awake(since: nil)
        case .stayAwake(.status): return .awake(since: awakeSince)
        case .pair(.start): return .text("rick://pair/AAAA")
        case .pair(.list): return .named([NamedInfo(name: "Yash's iPhone", detail: "phone:ab12cd34, connected, alerts on")])
        case .pair: return .text("done")
        default: return .none
        }
    }
}

@MainActor private func cli(_ args: [String], width: Int? = nil, _ backend: FakeEngine = FakeEngine()) async throws -> (Int32, Capture, FakeEngine) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pc" + UUID().uuidString.prefix(6), isDirectory: true)
    let home = RickHome(root: root)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let server = EngineServer(location: try SocketLocation.resolve(home: home, fallbackDirectory: root), policy: .identifier(PeerPolicy.ownIdentifier() ?? "none"), backend: backend)
    try server.start()
    defer { server.stop(); try? FileManager.default.removeItem(at: root) }
    let capture = Capture(), (interrupts, _) = AsyncStream<Void>.makeStream()
    let env = CLIEnvironment(home: home, out: { capture.write(out: $0) }, err: { capture.write(err: $0) }, readLine: { nil }, interactive: false, width: width, color: false, surface: "cli:test",
                             launchApp: { false }, appRunning: { true }, interrupts: interrupts, socketPath: SocketLocation.discover(home: home))
    return (await RickCLI.main(args, env: env), capture, backend)
}

@Test @MainActor func stayAwakeOnOffAndStatusTalkToTheEngine() async throws {
    let backend = FakeEngine()
    var (code, io, _) = try await cli(["stay-awake", "on", "--for", "2h"], backend)
    #expect(code == 0 && io.out.contains("Stay-awake is on") && io.out.contains("rick stay-awake off"))
    (code, io, _) = try await cli(["stay-awake", "status"], backend)
    #expect(code == 0 && io.out.contains("Stay-awake is on"))
    (code, io, _) = try await cli(["stay-awake", "off"], backend)
    #expect(code == 0 && io.out == "Stay-awake is off. The Mac sleeps as usual.\n")
    #expect(await backend.ops == [.stayAwake(.on(seconds: 7200)), .stayAwake(.status), .stayAwake(.off)])
}

@Test @MainActor func stayAwakeDefaultsToEightHoursAndRefusesNonsense() async throws {
    let backend = FakeEngine()
    _ = try await cli(["stay-awake", "on"], backend)
    #expect(await backend.ops == [.stayAwake(.on(seconds: 8 * 3600))])
    for args in [["stay-awake", "on", "--for", "0"], ["stay-awake", "on", "--for", "soon"], ["stay-awake", "forever"]] {
        let (code, io, fake) = try await cli(args)
        let sent = await fake.ops
        #expect(code == 2 && !io.err.isEmpty && sent.isEmpty, "\(args)")
    }
}

@Test @MainActor func pairPrintsTheLinkAndOnlyDrawsAQRCodeOnATerminal() async throws {
    let (code, piped, _) = try await cli(["pair"])
    #expect(code == 0 && piped.out.contains("rick://pair/AAAA") && !piped.out.contains("\u{1B}["))
    let (_, terminal, _) = try await cli(["pair"], width: 80)
    #expect(terminal.out.contains("\u{1B}[30;47m") && terminal.out.contains("rick://pair/AAAA"))
    let (_, json, _) = try await cli(["pair", "--json"])
    #expect(json.out.contains(#""link":"rick:\/\/pair\/AAAA""#) || json.out.contains(#""link":"rick://pair/AAAA""#))
}

@Test @MainActor func pairListRevokeAndTheApnsKeyReachTheEngine() async throws {
    let (_, list, _) = try await cli(["pair", "list"])
    #expect(list.out.contains("Yash's iPhone") && list.out.contains("phone:ab12cd34"))
    let (code, io, fake) = try await cli(["pair", "revoke", "ab12"])
    let revoked = await fake.ops
    #expect(code == 0 && io.out == "done\n" && revoked == [.pair(.revoke(id: "ab12"))])
    let key = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("k" + UUID().uuidString.prefix(6) + ".p8")
    try "PEM TEXT".write(to: key, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: key) }
    let (apns, _, pushed) = try await cli(["pair", "apns", "--key", key.path, "--key-id", "ABCDE12345", "--team-id", "FGHIJ67890", "--bundle-id", "com.rick.mobile"])
    let stored = await pushed.ops
    #expect(apns == 0 && stored == [.pair(.apns(pem: "PEM TEXT", keyID: "ABCDE12345", teamID: "FGHIJ67890", bundleID: "com.rick.mobile"))])
    let (bad, io2, _) = try await cli(["pair", "apns", "--key", "/nonexistent.p8", "--key-id", "A", "--team-id", "B", "--bundle-id", "c"])
    #expect(bad == 2 && io2.err.contains("Could not read"))
}

@Test func theQRCodeIsASquareOfHalfBlockRows() throws {
    let rows = try #require(QRCode.lines(PairingLinkSample.text))
    #expect(rows.count > 10)
    let widths = Set(rows.map { $0.unicodeScalars.filter { $0.value >= 0x20 && !($0.value == 0x1B) }.count })
    #expect(widths.count == 1, "every row is as wide as the code")
    #expect(rows.allSatisfy { $0.hasPrefix("\u{1B}[30;47m") && $0.hasSuffix("\u{1B}[0m") })
}

@Test func aCameraReadsTheLinkBackFromTheDrawnCode() throws {
    let rows = try #require(QRCode.lines("rick://pair/" + String(repeating: "Zq", count: 61)))
    let scale = 6
    let grid = rows.map { row -> [[Bool]] in
        let cells = row.replacingOccurrences(of: "\u{1B}[30;47m", with: "").replacingOccurrences(of: "\u{1B}[0m", with: "").map { $0 }
        return [cells.map { "\u{2588}\u{2580}".contains($0) }, cells.map { "\u{2588}\u{2584}".contains($0) }]
    }.flatMap { $0 }
    let width = grid[0].count * scale, height = grid.count * scale
    var pixels = [UInt8](repeating: 255, count: width * height)
    for (y, row) in grid.enumerated() { for (x, dark) in row.enumerated() where dark { for dy in 0..<scale { for dx in 0..<scale { pixels[(y * scale + dy) * width + x * scale + dx] = 0 } } } }
    let image = CIImage(bitmapData: Data(pixels), bytesPerRow: width, size: CGSize(width: width, height: height), format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
    let found = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])?.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    #expect(found == ["rick://pair/" + String(repeating: "Zq", count: 61)])
}

private enum PairingLinkSample { static let text = "rick://pair/" + String(repeating: "A", count: 123) }
