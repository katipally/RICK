import Darwin
import Foundation
import RChat
import RCore
import RHome
import RLink
import RStore
import Testing
@testable import REngine

private struct Phone {
    let identity = Identity(), id = UUID()
}

/// A phone paired over loopback with a code from the host, the way `rick pair` hands one out.
@MainActor private struct LinkRig {
    let rig: Rig, host: LinkHost, port: UInt16, secrets = MemorySecrets()
    var endpoint: Endpoint { Endpoint(host: "127.0.0.1", port: port, kind: .lan) }

    init(_ rig: Rig, mentions: @escaping @Sendable (String) async -> [LinkMention] = { _ in [] }) async throws {
        self.rig = rig
        host = LinkHost(home: rig.home, backend: rig.engine, secrets: secrets, macName: "Test Mac", advertise: false, mentions: mentions)
        port = try await host.start()
    }

    func code() async throws -> PairingPayload {
        guard case .text(let link) = try await host.perform(.start) else { throw EngineError(.internalError, "no code") }
        return try PairingPayload(text: link)
    }

    func pair(_ phone: Phone, name: String = "Test phone") async throws -> (client: LinkClient, code: PairingPayload) {
        let payload = try await code()
        return (try await LinkClient.connect(to: endpoint, device: phone.identity, deviceID: phone.id, name: name, macPublicKey: payload.macPublicKey, pairingSecret: payload.secret), payload)
    }

    func reconnect(_ phone: Phone, key: Data) async throws -> LinkClient {
        try await LinkClient.connect(to: endpoint, device: phone.identity, deviceID: phone.id, name: "Test phone", macPublicKey: key)
    }

    func stop() async { host.stop(); await rig.stop() }
}

private func collect(_ stream: LinkStream, until done: @Sendable (EventEnvelope) -> Bool) async -> [EventEnvelope] {
    var seen: [EventEnvelope] = []
    do { for try await event in stream.events { seen.append(event); if done(event) { break } } } catch {}
    return seen
}

private func ended(_ event: EventEnvelope) -> Bool { if case .turnEnded = event.event { true } else { false } }

@MainActor private func rejected(_ body: @MainActor () async throws -> LinkClient) async -> HandshakeReply.Reason? {
    do { _ = try await body(); return nil } catch LinkClientError.rejected(let reason) { return reason } catch { return nil }
}

/// A blocking TCP client for what the real client will not do: send recorded bytes, send garbage, and watch for the close.
private final class RawLink {
    let fd: Int32
    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: port.bigEndian, sin_addr: in_addr(s_addr: UInt32(0x7F000001).bigEndian), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard connected == 0 else { throw EngineError(.unavailable, "connect failed") }
    }
    deinit { close(fd) }
    func send(_ data: Data) { _ = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, data.count, 0) } }
    /// Everything the server sends until it closes or goes quiet for two seconds, and whether it closed.
    func read(_ frames: Int = .max) -> (data: Data, closed: Bool) {
        var all = Data(), buffer = [UInt8](repeating: 0, count: 65536), decoder = FrameDecoder(maxLength: Framing.limit), seen = 0
        while seen < frames {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n == 0 { return (all, true) }
            if n < 0 { return (all, false) }
            all += buffer[0..<n]
            seen += (try? decoder.push(Data(buffer[0..<n])).count) ?? 0
        }
        return (all, false)
    }
}

@Test @MainActor func aPhonePairsWithACodeRunsATaskAndFollowsItsEvents() async throws {
    let rig = try Rig()
    rig.script("hello", say("Hello phone"))
    let link = try await LinkRig(rig)
    let phone = Phone()
    let (client, code) = try await link.pair(phone)
    #expect(client.macName == "Test Mac" && client.macID == code.macID)
    guard case .task(let record) = try await client.request(.run(goal: "hello")) else { Issue.record("no task"); return }
    #expect(record.origin == "phone:" + phone.id.uuidString.prefix(8).lowercased())
    let stream = try await client.subscribe(task: record.id, since: 0)
    let seen = await collect(stream, until: ended)
    #expect(seen.contains { if case .textDelta("Hello phone") = $0.event { true } else { false } })
    let last = seen.last?.seq ?? 0
    client.close()
    let again = try await link.reconnect(phone, key: code.macPublicKey)
    let resumed = try await again.subscribe(task: nil, since: last - 1)
    #expect(await collect(resumed, until: { _ in true }).map(\.seq) == [last])
    await link.stop()
}

@Test @MainActor func aPhoneThatIsNotPairedGetsNothing() async throws {
    let rig = try Rig()
    let link = try await LinkRig(rig)
    let stranger = Phone(), key = Identity().publicKey
    #expect(await rejected { try await link.reconnect(stranger, key: key) } == .unknownDevice)
    #expect(await rejected { try await LinkClient.connect(to: link.endpoint, device: stranger.identity, deviceID: stranger.id, name: "x", macPublicKey: key, pairingSecret: Data(repeating: 7, count: 32)) } == .pairingClosed)
    let code = try await link.code()
    let wrong = try? await LinkClient.connect(to: link.endpoint, device: stranger.identity, deviceID: stranger.id, name: "x", macPublicKey: code.macPublicKey, pairingSecret: Data(repeating: 7, count: 32), timeout: .seconds(3))
    #expect(wrong == nil)
    let raw = try RawLink(port: link.port)
    raw.send(Framing.encode(Data("not a hello".utf8)))
    #expect(raw.read().closed)
    let oversized = try RawLink(port: link.port)
    oversized.send(Framing.encode(Data(count: Framing.handshakeLimit + 1)))
    #expect(oversized.read().closed)
    guard case .tasks(let tasks) = try await link.pair(Phone()).client.request(.tasks(limit: 10)) else { Issue.record("no list"); return }
    #expect(tasks.isEmpty)
    await link.stop()
}

@Test @MainActor func fiveWrongGuessesCloseTheCodeAndARightOneWorksOnlyOnce() async throws {
    let rig = try Rig()
    let link = try await LinkRig(rig)
    let code = try await link.code()
    for _ in 0..<PairingOffer.attempts {
        _ = try? await LinkClient.connect(to: link.endpoint, device: Identity(), deviceID: UUID(), name: "x", macPublicKey: code.macPublicKey, pairingSecret: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), timeout: .seconds(3))
    }
    #expect(await rejected { try await LinkClient.connect(to: link.endpoint, device: Identity(), deviceID: UUID(), name: "x", macPublicKey: code.macPublicKey, pairingSecret: code.secret) } == .pairingClosed)
    let fresh = try await link.code()
    _ = try await LinkClient.connect(to: link.endpoint, device: Identity(), deviceID: UUID(), name: "first", macPublicKey: fresh.macPublicKey, pairingSecret: fresh.secret)
    #expect(await rejected { try await LinkClient.connect(to: link.endpoint, device: Identity(), deviceID: UUID(), name: "second", macPublicKey: fresh.macPublicKey, pairingSecret: fresh.secret) } == .pairingClosed)
    await link.stop()
}

@Test @MainActor func aRecordedSessionReplayedToTheMacDoesNothing() async throws {
    let rig = try Rig()
    rig.script("replay me", say("done"))
    let link = try await LinkRig(rig)
    let phone = Phone()
    let (first, code) = try await link.pair(phone)
    first.close()

    let live = try RawLink(port: link.port)
    let handshake = ClientHandshake(device: phone.identity, deviceID: phone.id, name: "Test phone", macPublicKey: code.macPublicKey)
    var recorded = Framing.encode(try LinkJSON.encode(handshake.hello))
    live.send(recorded)
    let reply = live.read(1)
    var decoder = FrameDecoder(maxLength: Framing.limit)
    guard let frame = try decoder.push(reply.data).first, case .accept(let serverHello) = try LinkJSON.decode(HandshakeReply.self, from: frame) else { Issue.record("no accept"); return }
    var channel = try handshake.finish(serverHello)
    for message in [ClientMessage.hello(protocolVersion: protocolVersion), .request(id: 1, command: .run(goal: "replay me"))] {
        let sealed = Framing.encode(try channel.seal(try LinkJSON.encode(message)))
        recorded += sealed
        live.send(sealed)
    }
    _ = live.read(2)
    #expect(await waitUntil { (try? await rig.store.recent(limit: 10, excluding: nil).count) == 1 })

    let replay = try RawLink(port: link.port)
    replay.send(recorded)
    let heard = replay.read()
    #expect(heard.closed)
    var after = FrameDecoder(maxLength: Framing.limit), frames = try after.push(heard.data)
    #expect(frames.count <= 1, "at most the fresh plain server hello may come back, never an acknowledgement or a result")
    frames.removeAll()
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await rig.store.recent(limit: 10, excluding: nil).count == 1)
    await link.stop()
}

@Test @MainActor func aPhoneAnswersAnApprovalFirstAndTheNotchIsLate() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let link = try await LinkRig(rig)
    let phone = Phone()
    let (client, _) = try await link.pair(phone)
    guard case .task(let record) = try await client.request(.run(goal: "move the report")) else { Issue.record("no task"); return }
    let stream = try await client.subscribe(task: record.id, since: 0)
    var asked: ApprovalCard?
    for _ in 0..<500 where asked == nil {
        if case .approvals(let cards) = try await client.request(.approvals) { asked = cards.first }
        if asked == nil { try await Task.sleep(for: .milliseconds(20)) }
    }
    let card = try #require(asked)
    #expect(card.taskID == record.id && card.risk == .externalEffect)
    guard case .answered(let accepted) = try await client.request(.approve(id: card.id, decision: .allowOnce)) else { Issue.record("no answer"); return }
    #expect(accepted)
    guard case .answered(let late) = try await client.request(.approve(id: card.id, decision: .deny)) else { Issue.record("no answer"); return }
    #expect(!late, "a second answer to the same approval is stale")
    let seen = await collect(stream, until: ended)
    let resolved = seen.compactMap { envelope -> Surface? in if case .approvalResolved(_, let decision, let by) = envelope.event, decision == .allowOnce { by } else { nil } }
    #expect(resolved == [.phone(phone.id.uuidString.prefix(8).lowercased())])
    await link.stop()
}

private actor Recorder: EngineBackend {
    private(set) var ops: [Op] = []
    func info() async -> EngineInfo { EngineInfo(pid: 1, version: "t", startedAt: .now, running: 0, peers: "test") }
    func subscribe(task: TaskID?, since: UInt64) async throws -> EventSubscription { throw EngineError(.unsupported, "none") }
    func perform(_ op: Op) async throws -> Payload {
        ops.append(op)
        switch op {
        case .approve: return .answered(accepted: true)
        case .stayAwake(.off): return .awake(since: nil)
        case .stayAwake: return .awake(since: Date(timeIntervalSince1970: 5))
        default: return .none
        }
    }
}

@Test func aPhoneNeverRemembersAnAnswerAndRunsAsItsOwnSurface() async throws {
    let recorder = Recorder()
    let store = LinkStore(directory: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lk" + UUID().uuidString.prefix(6), isDirectory: true))
    let device = PairedDevice(id: UUID(), name: "P", publicKey: Identity().publicKey, created: .now)
    _ = try await LinkBridge.perform(.approve(id: "a_1", decision: .alwaysAllow), from: device, backend: recorder, store: store)
    _ = try await LinkBridge.perform(.setStayAwake(true), from: device, backend: recorder, store: store)
    let ops = await recorder.ops
    #expect(ops == [.approve(id: "a_1", decision: .allowOnce, surface: LinkBridge.surface(device)), .stayAwake(.on(seconds: LinkServer.phoneStayAwake))])
}

@Test func aPhoneSteersARunningTaskAsAnOrdinaryEngineSteerWithItsWordsUnchanged() async throws {
    let recorder = Recorder()
    let store = LinkStore(directory: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lk" + UUID().uuidString.prefix(6), isDirectory: true))
    let device = PairedDevice(id: UUID(), name: "P", publicKey: Identity().publicKey, created: .now)
    let reply = try await LinkBridge.perform(.steer(task: "t-1", text: "use the other folder"), from: device, backend: recorder, store: store)
    let ops = await recorder.ops
    #expect(reply == .none && ops == [.steer(task: "t-1", text: "use the other folder")])
}

@Test @MainActor func aPhoneSteersARunningTaskOverTheLinkAndHearsWhyWhenItIsOver() async throws {
    let rig = try Rig()
    rig.script("steer", applySteer)
    let link = try await LinkRig(rig)
    let (client, _) = try await link.pair(Phone())
    guard case .task(let record) = try await client.request(.run(goal: "steer me")) else { Issue.record("no task"); return }
    let stream = try await client.subscribe(task: record.id, since: 0)
    _ = await collect(stream) { if case .toolStarted = $0.event { true } else { false } }
    #expect(try await client.request(.steer(task: record.id, text: "use the other folder")) == LinkReply.none)
    let seen = await collect(stream, until: ended)
    #expect(seen.contains { if case .steered("use the other folder") = $0.event { true } else { false } })
    do { _ = try await client.request(.steer(task: record.id, text: "late")); Issue.record("steered a finished task") }
    catch LinkClientError.remote(let code, let why) { #expect(code == .notFound && why.contains("not running")) }
    await link.stop()
}

@Test func aPhoneCanAskWhetherTheMacStaysAwakeWithoutChangingIt() async throws {
    let recorder = Recorder()
    let store = LinkStore(directory: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lk" + UUID().uuidString.prefix(6), isDirectory: true))
    let device = PairedDevice(id: UUID(), name: "P", publicKey: Identity().publicKey, created: .now)
    let reply = try await LinkBridge.perform(.stayAwakeStatus, from: device, backend: recorder, store: store)
    #expect(reply == .stayAwake(since: Date(timeIntervalSince1970: 5)))
    #expect(await recorder.ops == [.stayAwake(.status)])
}

@Test @MainActor func theMacAnswersAnAtQueryOverTheLinkWithAtMostTheLimitAndNoFileAccess() async throws {
    let rig = try Rig()
    let link = try await LinkRig(rig) { query in
        (0..<100).map { LinkMention(group: .files, title: "\(query.count) \($0)", insert: "/x/\($0)") }
    }
    let (client, _) = try await link.pair(Phone())
    guard case .mentions(let rows) = try await client.request(.mentions(query: String(repeating: "q", count: 500))) else { Issue.record("no rows"); return }
    #expect(rows.count == LinkMention.limit)
    #expect(rows.first?.title == "100 0", "the query is cut to 100 characters before the Mac searches")
    await link.stop()
}

@Test @MainActor func aRevokedPhoneIsDisconnectedAndCannotComeBack() async throws {
    let rig = try Rig()
    let link = try await LinkRig(rig)
    let phone = Phone()
    let (client, code) = try await link.pair(phone)
    guard case .named(let listed) = try await link.host.perform(.list) else { Issue.record("no list"); return }
    #expect(listed.count == 1 && listed[0].detail.contains("connected"))
    _ = try await link.host.perform(.revoke(id: String(phone.id.uuidString.prefix(8))))
    #expect(await waitUntil { (try? await client.request(.approvals)) == nil })
    #expect(await rejected { try await link.reconnect(phone, key: code.macPublicKey) } == .unknownDevice)
    await link.stop()
}

@Test func offNetworkAccessNeedsTheICloudEntitlementAndASignedOutBuildSaysSo() {
    #expect(!Cloud.isConfigured { _ in nil })
    #expect(!Cloud.isConfigured { _ in ["CloudKit-Anonymous"] })
    #expect(Cloud.isConfigured { _ in ["CloudKit"] })
}

private final class FakeScreen: ScreenSource, @unchecked Sendable {
    private let lock = NSLock()
    private var emit: (@Sendable (ScreenFrame) -> Void)?
    private var died: (@Sendable () -> Void)?
    private var starts = 0, stops = 0, allowed: Bool
    init(allowed: Bool) { self.allowed = allowed }
    func access() -> Bool { lock.withLock { allowed } }
    func start(_ onFrame: @escaping @Sendable (ScreenFrame) -> Void, canTake: @escaping @Sendable () -> Bool, onEnd: @escaping @Sendable () -> Void) async throws { lock.withLock { starts += 1; emit = onFrame; died = onEnd } }
    func stop() async { lock.withLock { stops += 1; emit = nil; died = nil } }
    func push() { lock.withLock { emit }?(ScreenFrame(jpeg: Data([1, 2, 3]), width: 4, height: 3)) }
    func revokePermission() { lock.withLock { allowed = false } }
    func die() { lock.withLock { died }?() }
    var counts: (starts: Int, stops: Int) { lock.withLock { (starts, stops) } }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: Double) { lock.withLock { date += seconds } }
}

/// A phone watching a fake screen on a clock the test moves, with the host's own timer out of the way: `tick` runs only when the test says.
@MainActor private struct WatchRig {
    let rig: Rig, host: LinkHost, screen: FakeScreen, clock = FakeClock(), client: LinkClient

    init() async throws {
        rig = try Rig()
        screen = FakeScreen(allowed: true)
        let clock = clock
        host = LinkHost(home: rig.home, backend: rig.engine, secrets: MemorySecrets(), macName: "Test Mac", advertise: false, screen: screen, now: { clock.now })
        let port = try await host.start()
        guard case .text(let text) = try await host.perform(.start) else { throw EngineError(.internalError, "no code") }
        let code = try PairingPayload(text: text), phone = Phone()
        client = try await LinkClient.connect(to: Endpoint(host: "127.0.0.1", port: port, kind: .lan), device: phone.identity, deviceID: phone.id, name: "P", macPublicKey: code.macPublicKey, pairingSecret: code.secret)
    }

    func tick(after seconds: Double = 0) { clock.advance(seconds); host.server?.queue.sync { host.server?.tick() } }
    func stop() async { client.close(); host.stop(); await rig.stop() }
}

@Test @MainActor func theScreenIsOffUntilAPhoneAsksSendsFramesWhileOnAndStopsWhenThePhoneLeaves() async throws {
    let rig = try Rig()
    let screen = FakeScreen(allowed: true)
    let host = LinkHost(home: rig.home, backend: rig.engine, secrets: MemorySecrets(), macName: "Test Mac", advertise: false, screen: screen)
    let port = try await host.start()
    guard case .text(let text) = try await host.perform(.start) else { return }
    let code = try PairingPayload(text: text), phone = Phone()
    let client = try await LinkClient.connect(to: Endpoint(host: "127.0.0.1", port: port, kind: .lan), device: phone.identity, deviceID: phone.id, name: "P", macPublicKey: code.macPublicKey, pairingSecret: code.secret)
    #expect(screen.counts.starts == 0, "nothing is captured until a phone asks")
    #expect(try await client.request(.screen(true)) == .screen(.on))
    screen.push()
    var frames = client.frames.makeAsyncIterator()
    #expect(await frames.next()?.width == 4)
    client.close()
    #expect(await waitUntil { screen.counts.stops == 1 })
    host.stop(); await rig.stop()
}

@Test @MainActor func aMacWithoutScreenRecordingPermissionCapturesNothingAndSaysSo() async throws {
    let rig = try Rig()
    let screen = FakeScreen(allowed: false)
    let host = LinkHost(home: rig.home, backend: rig.engine, secrets: MemorySecrets(), macName: "Test Mac", advertise: false, screen: screen)
    let port = try await host.start()
    guard case .text(let text) = try await host.perform(.start) else { return }
    let code = try PairingPayload(text: text), phone = Phone()
    let client = try await LinkClient.connect(to: Endpoint(host: "127.0.0.1", port: port, kind: .lan), device: phone.identity, deviceID: phone.id, name: "P", macPublicKey: code.macPublicKey, pairingSecret: code.secret)
    #expect(try await client.request(.screen(true)) == .screen(.needsPermission))
    #expect(screen.counts.starts == 0)
    host.stop(); await rig.stop()
}

@Test @MainActor func aSendKeyStartsTheTaskOnceHoweverOftenItIsHeardAndSurvivesARestart() async throws {
    let rig = try Rig()
    rig.script("once", say("done"))
    let link = try await LinkRig(rig)
    let phone = Phone()
    let (client, _) = try await link.pair(phone)
    func send(_ goal: String, _ key: String?) async throws -> TaskRecord {
        guard case .task(let record) = try await client.request(.run(goal: goal, key: key)) else { throw EngineError(.internalError, "no task") }
        return record
    }
    async let first = send("once", "k1"), second = send("once", "k1")
    let (a, b) = try await (first, second)
    #expect(a.id == b.id, "two sends at the same moment join one task")
    let retry = try await send("once", "k1"), other = try await send("once", "k2"), keyless = try await send("once", nil)
    #expect(retry.id == a.id, "a retry after the answer is lost returns the same task")
    #expect(other.id != a.id && keyless.id != a.id && other.id != keyless.id, "another key, or none, is a new task")
    guard case .tasks(let all) = try await client.request(.tasks(limit: 50)) else { return }
    #expect(all.filter { $0.goal == "once" }.count == 3)
    let reopened = RunKeys(directory: link.rig.home.root.appendingPathComponent("link", isDirectory: true))
    let again = try await reopened.run(key: phone.id.uuidString + ":k1", goal: "once", origin: "x", lookup: { _ in nil }, start: { throw EngineError(.internalError, "started again") })
    #expect(again.id == a.id)
    await link.stop()
}

@Test @MainActor func aWatchStopsByItselfAfterTheLimitAndOnlyAnExplicitAskStartsItAgain() async throws {
    let watch = try await WatchRig()
    #expect(try await watch.client.request(.screen(true)) == .screen(.on))
    watch.tick(after: LinkServer.watchLimit - 1)
    #expect(watch.screen.counts == (1, 0), "still inside the limit")
    watch.tick(after: 2)
    var ends = watch.client.ends.makeAsyncIterator()
    #expect(await ends.next() == .timedOut)
    #expect(await waitUntil { watch.screen.counts.stops == 1 })
    watch.tick(after: LinkServer.watchLimit)
    #expect(watch.screen.counts == (1, 1), "nothing starts it again by itself")
    #expect(try await watch.client.request(.screen(true)) == .screen(.on))
    #expect(watch.screen.counts == (2, 1))
    await watch.stop()
}

@Test @MainActor func askingAgainWhileWatchingRenewsTheLimit() async throws {
    let watch = try await WatchRig()
    #expect(try await watch.client.request(.screen(true)) == .screen(.on))
    watch.tick(after: LinkServer.watchLimit - 60)
    #expect(try await watch.client.request(.screen(true)) == .screen(.on))
    watch.tick(after: LinkServer.watchLimit - 60)
    #expect(watch.screen.counts == (1, 0), "a full limit has not passed since the renewal")
    watch.tick(after: 120)
    #expect(await waitUntil { watch.screen.counts.stops == 1 })
    await watch.stop()
}

@Test @MainActor func lostScreenRecordingPermissionEndsTheWatchAndTheCaptureWithoutAsking() async throws {
    let watch = try await WatchRig()
    #expect(try await watch.client.request(.screen(true)) == .screen(.on))
    watch.tick()
    #expect(watch.screen.counts == (1, 0), "permission still held")
    watch.screen.revokePermission()
    watch.tick()
    var ends = watch.client.ends.makeAsyncIterator()
    #expect(await ends.next() == .needsPermission)
    #expect(await waitUntil { watch.screen.counts.stops == 1 })
    await watch.stop()
}

@Test @MainActor func aCaptureThatDiesOnItsOwnIsStoppedAndTheWatchingPhoneToldSo() async throws {
    let watch = try await WatchRig()
    #expect(try await watch.client.request(.screen(true)) == .screen(.on))
    watch.screen.die()
    var ends = watch.client.ends.makeAsyncIterator()
    #expect(await ends.next() == .unavailable)
    #expect(await waitUntil { watch.screen.counts.stops == 1 })
    await watch.stop()
}

@Test @MainActor func everyOtherWayAWatchEndsStopsTheCaptureToo() async throws {
    let asked = try await WatchRig()
    #expect(try await asked.client.request(.screen(true)) == .screen(.on))
    #expect(try await asked.client.request(.screen(false)) == .screen(.off))
    #expect(await waitUntil { asked.screen.counts.stops == 1 })
    await asked.stop()

    let revoked = try await WatchRig()
    #expect(try await revoked.client.request(.screen(true)) == .screen(.on))
    revoked.host.server?.store.devices.forEach { revoked.host.server?.revoke($0.id) }
    #expect(await waitUntil { revoked.screen.counts.stops == 1 })
    await revoked.stop()
}
