import CloudKit
import Foundation
import RCore
import RHome
import RLink
import Testing
@testable import REngine
@testable import RLink

/// iCloud's private database as two devices share it: every device keeps its own place in the log, as with CloudKit change tokens.
private actor FakeICloud {
    private(set) var log: [any RelayModel] = []
    func add(_ models: [any RelayModel]) { log += models }
    func since(_ index: Int) -> ([any RelayModel], Int) { (Array(log[index...]), log.count) }
}

private actor FakeRelay: RelayChannel {
    private let cloud: FakeICloud
    private var place = 0
    var status: RelayAccount
    private(set) var fetchedCount = 0
    init(_ cloud: FakeICloud, status: RelayAccount = .available) { self.cloud = cloud; self.status = status }
    func account() async -> RelayAccount { status }
    func save(_ models: [any RelayModel]) async throws { await cloud.add(models) }
    func delete(_ names: [String]) async throws {}
    func fetchChanges(everything: Bool) async throws -> RelayChanges {
        fetchedCount += 1
        let (models, end) = await cloud.since(everything ? 0 : place)
        place = end
        return RelayChanges(items: models.compactMap { RelayItem($0.record(in: Relay.zoneID)) })
    }
}

/// Two sockets on this machine that find each other the way two NATed peers would.
private let loopback: PunchSeams = {
    var seams = PunchSeams()
    seams.gather = { sockets, nonce, certificate in
        PunchInfo(nonce: nonce, nat: .consistent, candidates: [Candidate(.host, HostPort(host: "127.0.0.1", port: sockets.port)!)], certificate: certificate)
    }
    seams.punch = { sockets, _, peer, role, window in await sockets.run(Punch.Session(nonce: peer.nonce, role: role, targets: peer.candidates), window: window) }
    return seams
}()

private func host(_ rig: Rig, relay: (any RelayChannel)?) throws -> LinkHost {
    LinkHost(home: rig.home, backend: rig.engine, secrets: MemorySecrets(), macName: "Test Mac", advertise: false, mentions: { _ in [] }, screen: nil, now: Date.init, relay: relay, seams: loopback)
}

/// A phone paired over loopback the way `rick pair` does it, ready to meet the Mac again from far away.
@MainActor private func pairedPhone(with host: LinkHost) async throws -> (identity: Identity, id: UUID, mac: PairingPayload) {
    let port = try await host.start()
    guard case .text(let link) = try await host.perform(.start) else { throw EngineError(.internalError, "no code") }
    let code = try PairingPayload(text: link), identity = Identity(), id = UUID()
    let first = try await LinkClient.connect(to: Endpoint(host: "127.0.0.1", port: port, kind: .lan), device: identity, deviceID: id, name: "Test phone", macPublicKey: code.macPublicKey, pairingSecret: code.secret)
    first.close()
    return (identity, id, code)
}

@Test @MainActor func theRelayResponderIsOffAndDoctorSaysLanOnlyUnlessTheBuildCarriesTheContainer() async throws {
    #expect(Cloud.relay { _ in nil } == nil)
    #expect(Cloud.relay { _ in ["CloudKit"] } == nil, "the service without the container would trap CloudKit")
    let rig = try Rig()
    let local = try host(rig, relay: nil)
    #expect(local.responder == nil)
    let check = await local.doctor().first { $0.name == "phone away from home" }
    #expect(check == DoctorCheck("phone away from home", .warn, "iCloud not configured (LAN only)"))
    local.stop()
    await rig.stop()
}

@Test @MainActor func doctorNamesICloudReadyOrWhyTheAccountCannotBeUsed() async {
    let cloud = FakeICloud()
    #expect(await Cloud.doctor(FakeRelay(cloud)) == DoctorCheck("phone away from home", .ok, "iCloud ready"))
    #expect(await Cloud.doctor(FakeRelay(cloud, status: .signedOut)).detail.contains("not signed in"))
    #expect(await Cloud.doctor(FakeRelay(cloud, status: .restricted)).detail.contains("restricted"))
    let error = await Cloud.doctor(FakeRelay(cloud, status: .unavailable("iCloud did not answer.")))
    #expect(error.level == .warn && error.detail.contains("iCloud did not answer."))
}

@Test @MainActor func aPairedPhoneAwayFromHomeMeetsTheMacAndRunsTheSameCommandsAsOnTheLocalNetwork() async throws {
    let rig = try Rig()
    rig.script("far away", say("Hello from the Mac"))
    let cloud = FakeICloud()
    let link = try host(rig, relay: FakeRelay(cloud))
    let phone = try await pairedPhone(with: link)
    let responder = try #require(link.responder)
    let meeting = Task { await Rendezvous.dial(relay: FakeRelay(cloud), macID: phone.mac.macID, deviceID: phone.id, seams: loopback) }
    let serving = Task { for _ in 0..<80 where !Task.isCancelled { await responder.poll(); try? await Task.sleep(for: .milliseconds(250)) } }
    defer { serving.cancel() }
    let met = try #require(await meeting.value)
    #expect(met.remote.host == "127.0.0.1")
    let client = try await LinkClient.connect(over: met.connection, device: phone.identity, deviceID: phone.id, name: "Test phone", macPublicKey: phone.mac.macPublicKey)
    #expect(client.macName == "Test Mac")
    guard case .task(let record) = try await client.request(.run(goal: "far away")) else { Issue.record("no task"); return }
    #expect(record.origin == "phone:" + phone.id.uuidString.prefix(8).lowercased())
    guard case .named(let listed) = try await link.perform(.list) else { Issue.record("no list"); return }
    #expect(listed.first?.detail.contains("connected") == true)
    client.close()
    link.stop()
    await rig.stop()
}

@Test @MainActor func anOfferFromAPhoneThatIsNotPairedOrWithoutACertificateGetsNoAnswer() async throws {
    let rig = try Rig()
    let cloud = FakeICloud()
    let link = try host(rig, relay: FakeRelay(cloud))
    let phone = try await pairedPhone(with: link)
    let responder = try #require(link.responder)
    let info = PunchInfo(nat: .consistent, candidates: [Candidate(.host, HostPort(host: "127.0.0.1", port: 9)!)], certificate: Data(repeating: 1, count: 32))
    await cloud.add([RelayOffer(macID: phone.mac.macID, deviceID: UUID(), info: info),
                     RelayOffer(macID: phone.mac.macID, deviceID: phone.id, info: PunchInfo(nat: .consistent, candidates: info.candidates)),
                     RelayOffer(macID: UUID(), deviceID: phone.id, info: info)])
    let started = ContinuousClock.now
    await responder.poll()
    #expect(ContinuousClock.now - started < .seconds(5))
    #expect(await cloud.log.allSatisfy { $0 is RelayOffer }, "nothing was answered")
    link.stop()
    await rig.stop()
}

@Test @MainActor func aMacWithNoPairedPhoneNeverReadsICloud() async throws {
    let rig = try Rig()
    let cloud = FakeICloud()
    let relay = FakeRelay(cloud)
    let link = try host(rig, relay: relay)
    _ = try await link.start()
    await link.responder?.poll()
    #expect(await relay.fetchedCount == 0)
    link.stop()
    await rig.stop()
}

@Test @MainActor func aPhoneGivesUpWhenNoAnswerComesAndLeavesNothingRunning() async {
    let cloud = FakeICloud()
    let started = ContinuousClock.now
    let met = await Rendezvous.dial(relay: FakeRelay(cloud), macID: UUID(), deviceID: UUID(), seams: loopback, limit: 3)
    #expect(met == nil && ContinuousClock.now - started < .seconds(8))
    #expect(await cloud.log.count == 1, "one offer, and no second attempt")
}
