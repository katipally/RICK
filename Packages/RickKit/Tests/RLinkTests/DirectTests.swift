import CloudKit
import Foundation
import Network
import Testing
@testable import RLink

private func bytes(_ values: [UInt8]) -> Data { Data(values) }

private let rfcTransaction = bytes([0xB7, 0xE7, 0xA7, 0x01, 0xBC, 0x34, 0xD6, 0x86, 0xFA, 0x87, 0xDF, 0xAE])
private let software: [UInt8] = [0x80, 0x22, 0x00, 0x0B] + Array("test vector".utf8) + [0x20]
private let integrity: [UInt8] = [0x00, 0x08, 0x00, 0x14, 0x2B, 0x91, 0xF5, 0x99, 0xFD, 0x9E, 0x90, 0xC3, 0x8C, 0x74, 0x89, 0xF9, 0x2A, 0xF9, 0xBA, 0x53, 0xF0, 0x6B, 0xE7, 0xD7]
private let fingerprint: [UInt8] = [0x80, 0x28, 0x00, 0x04, 0xC0, 0x7D, 0x4C, 0x96]

/// RFC 5769 section 2.2 and 2.3.
private func rfcResponse(ipv6: Bool) -> Data {
    let mapped: [UInt8] = ipv6
        ? [0x00, 0x20, 0x00, 0x14, 0x00, 0x02, 0xA1, 0x47, 0x01, 0x13, 0xA9, 0xFA, 0xA5, 0xD3, 0xF1, 0x79, 0xBC, 0x25, 0xF4, 0xB5, 0xBE, 0xD2, 0xB9, 0xD9]
        : [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, 0xA1, 0x47, 0xE1, 0x12, 0xA6, 0x43]
    let body = software + mapped + integrity + fingerprint
    return bytes([0x01, 0x01, UInt8(body.count >> 8), UInt8(body.count & 0xFF), 0x21, 0x12, 0xA4, 0x42]) + rfcTransaction + bytes(body)
}

@Suite("STUN")
struct StunTests {
    @Test func rfc5769IPv4ResponseGivesItsMappedAddress() {
        #expect(Stun.mapped(in: rfcResponse(ipv6: false), transaction: rfcTransaction) == HostPort(host: "192.0.2.1", port: 32853))
    }

    @Test func rfc5769IPv6ResponseGivesItsMappedAddress() {
        #expect(Stun.mapped(in: rfcResponse(ipv6: true), transaction: rfcTransaction) == HostPort(host: "2001:db8:1234:5678:11:2233:4455:6677", port: 32853))
    }

    @Test func aRequestIsTheHeaderAndTheTransaction() {
        #expect(Stun.request(transaction: rfcTransaction) == bytes([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42]) + rfcTransaction)
        #expect(Stun.newTransaction().count == 12 && Stun.newTransaction() != Stun.newTransaction())
    }

    @Test func anotherTransactionIsNotAnAnswer() {
        #expect(Stun.mapped(in: rfcResponse(ipv6: false), transaction: Stun.newTransaction()) == nil)
    }

    @Test func anOlderServerMappedAddressIsTakenWithoutTheXor() {
        let attribute: [UInt8] = [0x00, 0x01, 0x00, 0x08, 0x00, 0x01, 0x1F, 0x90, 203, 0, 113, 7]
        let message = bytes([0x01, 0x01, 0x00, UInt8(attribute.count), 0x21, 0x12, 0xA4, 0x42]) + rfcTransaction + bytes(attribute)
        #expect(Stun.mapped(in: message, transaction: rfcTransaction) == HostPort(host: "203.0.113.7", port: 8080))
    }

    @Test func errorsTruncationsAndNoiseAreNotAnswers() {
        var error = rfcResponse(ipv6: false)
        error[0] = 0x01
        error[1] = 0x11
        #expect(Stun.mapped(in: error, transaction: rfcTransaction) == nil)
        #expect(Stun.mapped(in: rfcResponse(ipv6: false).prefix(30), transaction: rfcTransaction) == nil)
        #expect(Stun.mapped(in: Data(repeating: 0, count: 40), transaction: rfcTransaction) == nil)
        #expect(Stun.mapped(in: Data(), transaction: rfcTransaction) == nil)
        var cookieless = rfcResponse(ipv6: false)
        cookieless[4] = 0
        #expect(Stun.mapped(in: cookieless, transaction: rfcTransaction) == nil)
    }

    @Test func anAttributeThatRunsPastTheMessageIsRefused() {
        var message = rfcResponse(ipv6: false)
        message[22] = 0xFF
        #expect(Stun.mapped(in: message, transaction: rfcTransaction) == nil)
    }
}

@Suite("Candidates")
struct CandidateTests {
    private func host(_ text: String, _ port: UInt16 = 5000) -> HostPort { HostPort(host: text, port: port)! }

    @Test func addressesAreWrittenOneWay() {
        #expect(host("2001:DB8:0:0:0:0:0:1").host == "2001:db8::1")
        #expect(host("2001:DB8:0:0:0:0:0:1") == host("2001:db8::1"))
        #expect(HostPort(host: "not an address", port: 1) == nil && HostPort(host: "999.1.1.1", port: 1) == nil && HostPort(host: "mac.local", port: 1) == nil)
    }

    @Test func onlyAddressesAPeerCouldReachAreRoutable() {
        for text in ["192.168.1.20", "10.0.0.5", "100.64.3.2", "203.0.113.9", "2001:db8::1", "2a00:1450::1"] { #expect(host(text).isRoutable, "\(text)") }
        for text in ["0.0.0.0", "127.0.0.1", "169.254.4.4", "224.0.0.1", "255.255.255.255", "::", "::1", "fe80::1", "fd00::1", "fc12::1", "ff02::1", "::ffff:1.2.3.4"] { #expect(!host(text).isRoutable, "\(text)") }
        #expect(!host("203.0.113.9", 0).isRoutable)
    }

    @Test func addressesDecodeOnlyWhenTheyAreAddresses() throws {
        let good = try LinkJSON.decode(HostPort.self, from: Data(#"{"host":"2001:0db8::1","port":9}"#.utf8))
        #expect(good == host("2001:db8::1", 9))
        #expect(throws: LinkError.malformed) { try LinkJSON.decode(HostPort.self, from: Data(#"{"host":"example.com","port":9}"#.utf8)) }
    }

    @Test func oneAnswerCannotBeComparedTwoThatAgreeAreConsistentTwoThatDisagreeAreSymmetric() {
        let a = host("203.0.113.9", 4000)
        #expect(NAT(mapped: []) == .unknown && NAT(mapped: [a]) == .unknown)
        #expect(NAT(mapped: [a, a]) == .consistent)
        #expect(NAT(mapped: [a, host("203.0.113.9", 4001)]) == .symmetric)
        #expect(NAT(mapped: [a, host("203.0.113.10", 4000)]) == .symmetric)
    }

    @Test func aConsistentNATPublishesItsMappingAndAHostBeforeAMappedOne() {
        let mapped = host("203.0.113.9", 4000)
        let found = Gathering(local: [host("192.168.1.20", 5000), host("fe80::1", 5000), host("fd00::2", 5000), host("2001:db8::7", 5000), host("169.254.1.1", 5000)], mapped4: [mapped, mapped], mapped6: [host("2001:db8::7", 5000)])
        #expect(found.nat == .consistent && found.canPunch)
        #expect(found.candidates == [Candidate(.host, host("2001:db8::7")), Candidate(.host, host("192.168.1.20")), Candidate(.mapped, mapped)])
    }

    @Test func aSymmetricNATKeepsItsMappingOutAndNeedsIPv6ToBeWorthTrying() {
        let wide = Gathering(local: [host("192.168.1.20")], mapped4: [host("203.0.113.9", 4000), host("203.0.113.9", 4001)], mapped6: [])
        #expect(wide.nat == .symmetric && wide.candidates == [Candidate(.host, host("192.168.1.20"))] && !wide.canPunch)
        let withIPv6 = Gathering(local: [host("192.168.1.20"), host("2001:db8::7")], mapped4: [host("203.0.113.9", 4000), host("203.0.113.9", 4001)], mapped6: [])
        #expect(withIPv6.canPunch)
    }

    @Test func noNetworkMeansNothingToTry() {
        let none = Gathering(local: [], mapped4: [], mapped6: [])
        #expect(none.candidates.isEmpty && !none.canPunch && none.nat == .unknown)
    }

    @Test func anIPv6OnlyPhoneStillHasACandidate() {
        let found = Gathering(local: [host("2001:db8::7")], mapped4: [], mapped6: [host("2001:db8::7")])
        #expect(found.canPunch && found.candidates == [Candidate(.host, host("2001:db8::7"))])
    }

    @Test func anIPv4OnlyPhoneBehindACone() {
        let found = Gathering(local: [host("192.168.1.20")], mapped4: [host("203.0.113.9", 4000), host("203.0.113.9", 4000)], mapped6: [])
        #expect(found.canPunch && found.candidates.map(\.kind) == [.host, .mapped])
    }

    @Test func priorityRanksHostBeforeMappedAndIPv6BeforeIPv4() {
        let order = [Candidate(.host, host("2001:db8::1")), Candidate(.host, host("10.0.0.1")), Candidate(.mapped, host("2001:db8::2")), Candidate(.mapped, host("203.0.113.9"))]
        #expect(order.map(\.priority) == order.map(\.priority).sorted(by: >) && Set(order.map(\.priority)).count == 4)
        #expect(Candidates.tidy(order.reversed()) == order)
    }

    @Test func aPeerCannotMakeUsSprayPacketsAtJunk() {
        let junk = (0..<100).map { Candidate(.host, host("10.0.\($0 / 200).\($0 % 200 + 1)", UInt16(1000 + $0))) }
        let hostile = junk + [Candidate(.host, host("127.0.0.1")), Candidate(.mapped, host("224.0.0.9")), Candidate(.host, host("fe80::1")), Candidate(.host, host("10.0.0.1", 0))]
        let info = PunchInfo(nat: .consistent, candidates: hostile)
        #expect(info.usable.count == Candidates.privateLimit && !info.usable.contains { !$0.address.isRoutable })
    }

    @Test func aCrowdOfInterfacesNeverPushesOutTheMappedAddress() {
        let mapped = host("203.0.113.9", 4000)
        let docker = (1...5).map { host("172.17.\($0).1") }
        let v6 = ["2001:db8::1", "2001:db8::2", "2001:db8::3"].map { host($0) }
        let found = Gathering(local: docker + v6, mapped4: [mapped, mapped], mapped6: [])
        #expect(found.nat == .consistent && found.canPunch)
        #expect(found.candidates.contains(Candidate(.mapped, mapped)))
        #expect(found.candidates.count == 1 + 3 + Candidates.privateLimit && found.candidates.count <= Candidates.limit)
        #expect(found.candidates.map(\.priority) == found.candidates.map(\.priority).sorted(by: >))
    }

    @Test func manyIPv4InterfacesStillPunchThroughTheirMappedAddress() {
        let local = (1...12).map { host("10.\($0).0.1") }
        let cone = Gathering(local: local, mapped4: [host("203.0.113.9", 4000), host("203.0.113.9", 4000)], mapped6: [])
        #expect(cone.canPunch && cone.candidates.contains { $0.kind == .mapped } && cone.candidates.count == 1 + Candidates.privateLimit)
        let symmetric = Gathering(local: local, mapped4: [host("203.0.113.9", 4000), host("203.0.113.9", 4001)], mapped6: [])
        #expect(!symmetric.canPunch && symmetric.candidates.count == Candidates.privateLimit)
    }

    @Test func mappedAndGlobalIPv6AddressesTakeTheSlotsBeforeInterfacesDo() {
        let v6 = (1...10).map { host("2001:db8::\($0)") }
        let found = Gathering(local: v6 + [host("192.168.1.2")], mapped4: [host("203.0.113.9", 4000), host("203.0.113.9", 4000)], mapped6: [])
        #expect(found.candidates.count == Candidates.limit && found.candidates.contains { $0.kind == .mapped } && !found.candidates.contains { !$0.address.isIPv6 && $0.kind == .host })
    }

    @Test func theSameAddressTwiceKeepsTheBetterKind() {
        let tidy = Candidates.tidy([Candidate(.mapped, host("2001:db8::1")), Candidate(.host, host("2001:db8::1"))])
        #expect(tidy == [Candidate(.host, host("2001:db8::1"))])
    }
}

@Suite("Punch signaling")
struct PunchSignalTests {
    private let info = PunchInfo(nonce: Data(repeating: 9, count: 16), nat: .consistent,
                                 candidates: [Candidate(.host, HostPort(host: "192.168.1.20", port: 5000)!), Candidate(.mapped, HostPort(host: "203.0.113.9", port: 4000)!), Candidate(.host, HostPort(host: "2001:db8::7", port: 5000)!)])

    @Test func theOfferAndTheAnswerRoundTripWithTheirPunchInfoEncrypted() throws {
        let mac = UUID(), device = UUID(), now = Date(timeIntervalSince1970: 1_800_000_000)
        let offer = RelayOffer(macID: mac, deviceID: device, info: info, createdAt: now)
        let offerRecord = offer.record(in: Relay.zoneID)
        #expect(offerRecord.recordType == "Offer" && offer.recordName == "offer.\(device.uuidString)" && offerRecord["punch"] == nil)
        #expect(RelayOffer(offerRecord) == offer && RelayItem(offerRecord) == .offer(offer))
        let answer = RelayAnswer(macID: mac, deviceID: device, info: info, createdAt: now)
        let answerRecord = answer.record(in: Relay.zoneID)
        #expect(answerRecord.recordType == "Answer" && answer.recordName == "answer.\(device.uuidString)" && answerRecord["punch"] == nil)
        #expect(RelayAnswer(answerRecord) == answer && RelayItem(answerRecord) == .answer(answer))
        #expect(RelayOffer(answerRecord) == nil && RelayAnswer(offerRecord) == nil)
    }

    @Test func anOfferLivesAMinuteAndASecondOfferReplacesTheFirst() {
        let mac = UUID(), device = UUID(), now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = RelayOffer(macID: mac, deviceID: device, info: info, createdAt: now)
        #expect(first.expiresAt == now.addingTimeInterval(60) && RelayAnswer(macID: mac, deviceID: device, info: info, createdAt: now).expiresAt == first.expiresAt)
        #expect(RelayItem.offer(first).expiresAt == first.expiresAt)
        #expect(first.recordName == RelayOffer(macID: mac, deviceID: device, info: PunchInfo(nat: .unknown, candidates: []), createdAt: now.addingTimeInterval(5)).recordName)
        #expect(first.recordName != RelayOffer(macID: mac, deviceID: UUID(), info: info, createdAt: now).recordName)
    }

    @Test func anOfferWithoutItsPunchInfoIsRefused() {
        let record = RelayOffer(macID: UUID(), deviceID: UUID(), info: info).record(in: Relay.zoneID)
        record.encryptedValues["punch"] = Data("not json".utf8)
        #expect(RelayOffer(record) == nil)
        record.encryptedValues["punch"] = nil
        #expect(RelayOffer(record) == nil)
    }

    @Test func aFreshOfferHasAFreshNonceAndAWrongSizedOneIsInvalid() {
        #expect(PunchInfo(nat: .unknown, candidates: []).nonce != PunchInfo(nat: .unknown, candidates: []).nonce)
        #expect(PunchInfo(nat: .unknown, candidates: []).isValid)
        #expect(!PunchInfo(nonce: Data(count: 4), nat: .unknown, candidates: []).isValid)
    }

    @Test func gatheringBecomesAnOfferWithItsNATAndCandidates() {
        let found = Gathering(local: [HostPort(host: "2001:db8::7", port: 5000)!], mapped4: [], mapped6: [])
        let offer = PunchInfo(found)
        #expect(offer.nat == found.nat && offer.candidates == found.candidates && offer.isValid)
    }
}

@Suite("Punch families")
struct PunchFamilyTests {
    private func candidate(_ kind: Candidate.Kind, _ text: String) -> Candidate { Candidate(kind, HostPort(host: text, port: 5000)!) }
    private func info(_ candidates: Candidate...) -> PunchInfo { PunchInfo(nat: .consistent, candidates: candidates) }

    @Test func aMappedIPv4AddressMeetsAnyIPv4Phone() {
        let mac = info(candidate(.mapped, "203.0.113.9"), candidate(.host, "192.168.1.2"))
        let phone = info(candidate(.mapped, "198.51.100.4"), candidate(.host, "10.0.0.7"))
        #expect(mac.reaches(phone) && phone.reaches(mac))
    }

    @Test func anIPv6OnlyPeerMeetsAnIPv4OnlyPeerNeverEvenWithMappedAddresses() {
        let v6 = info(candidate(.host, "2001:db8::1"), candidate(.mapped, "2001:db8::1"))
        let v4 = info(candidate(.mapped, "203.0.113.9"), candidate(.host, "192.168.1.2"))
        #expect(!v6.reaches(v4) && !v4.reaches(v6))
    }

    @Test func bothEndsWithGlobalIPv6MeetWhateverTheirIPv4Is() {
        let a = info(candidate(.host, "2001:db8::1"), candidate(.host, "192.168.1.2"))
        let b = info(candidate(.host, "2001:db8::2"))
        #expect(a.reaches(b) && b.reaches(a))
    }

    @Test func aPhoneCannotReachAMacWhoseOnlyIPv4IsAnInterfaceButTheMacCanSendToThePhone() {
        let phone = info(candidate(.mapped, "198.51.100.4"), candidate(.host, "10.0.0.7"))
        let mac = info(candidate(.host, "192.168.1.2"), candidate(.host, "2001:db8::1"))
        #expect(!phone.reaches(mac) && mac.reaches(phone))
    }

    @Test func nothingReachesAnythingAndJunkIsLeftOut() {
        #expect(!info().reaches(info(candidate(.mapped, "203.0.113.9"))))
        #expect(!info(candidate(.host, "10.0.0.7")).reaches(info(candidate(.mapped, "127.0.0.1"))))
    }
}

@Suite("Punch protocol")
struct PunchProtocolTests {
    private let nonce = Data(repeating: 3, count: 16)
    private let peer = HostPort(host: "203.0.113.9", port: 4000)!

    @Test func aProbeIsTwentyOneBytesAndRoundTrips() throws {
        for role in [Punch.Role.phone, .mac] {
            for echo in [false, true] {
                let probe = Punch.Probe(nonce: nonce, role: role, echo: echo)
                #expect(probe.encoded.count == 21 && Punch.Probe(probe.encoded) == probe)
            }
        }
    }

    @Test func aProbeProvesTheNonceWithoutSendingIt() {
        let nonce = Data((1...16).map { UInt8($0) })
        let probe = Punch.Probe(nonce: nonce, role: .phone, echo: false)
        #expect(probe.isFrom(nonce) && !probe.isFrom(Data(repeating: 4, count: 16)))
        #expect(probe.encoded.range(of: nonce) == nil && probe.encoded.range(of: Data(nonce.prefix(8))) == nil)
        #expect(Punch.Probe(nonce: nonce, role: .phone, echo: false).encoded == probe.encoded)
    }

    @Test func aProbeThatClaimsMoreThanItWasSentWithIsIgnored() {
        var session = Punch.Session(nonce: nonce, role: .mac, targets: [])
        var forged = Punch.Probe(nonce: nonce, role: .phone, echo: false).encoded
        forged[4] |= 1
        #expect(session.receive(forged, from: peer) == .ignore && session.targets.isEmpty)
        var phone = Punch.Session(nonce: nonce, role: .phone, targets: [])
        var recast = Punch.Probe(nonce: nonce, role: .phone, echo: false).encoded
        recast[4] = Punch.Role.mac.rawValue << 1
        #expect(phone.receive(recast, from: peer) == .ignore)
    }

    @Test func probesThatAreNotOursDecodeToNothing() {
        let good = Punch.Probe(nonce: nonce, role: .mac, echo: false).encoded
        #expect(Punch.Probe(good.dropLast()) == nil && Punch.Probe(good + [0]) == nil && Punch.Probe(Data()) == nil)
        var wrongMagic = good
        wrongMagic[0] = 0
        #expect(Punch.Probe(wrongMagic) == nil)
        var wrongFlags = good
        wrongFlags[4] = 9
        #expect(Punch.Probe(wrongFlags) == nil)
    }

    @Test func strayWrongNonceAndOwnRoleProbesAreIgnored() {
        var session = Punch.Session(nonce: nonce, role: .phone, targets: [])
        #expect(session.receive(Data("hello".utf8), from: peer) == .ignore)
        #expect(session.receive(Punch.Probe(nonce: Data(repeating: 4, count: 16), role: .mac, echo: true).encoded, from: peer) == .ignore)
        #expect(session.receive(Punch.Probe(nonce: nonce, role: .phone, echo: true).encoded, from: peer) == .ignore)
        #expect(session.targets.isEmpty)
    }

    @Test func aPathIsConfirmedOnlyWhenThePeerSaysItHeardUs() {
        var phone = Punch.Session(nonce: nonce, role: .phone, targets: [Candidate(.mapped, peer)])
        var mac = Punch.Session(nonce: nonce, role: .mac, targets: [Candidate(.mapped, HostPort(host: "198.51.100.2", port: 5000)!)])
        let phoneAddress = HostPort(host: "198.51.100.2", port: 5000)!
        #expect(Punch.Probe(phone.probe(to: peer))?.echo == false)
        #expect(mac.receive(phone.probe(to: peer), from: phoneAddress) == .reply)
        #expect(Punch.Probe(mac.probe(to: phoneAddress))?.echo == true)
        #expect(phone.receive(mac.probe(to: phoneAddress), from: peer) == .confirmed)
        #expect(Punch.Probe(phone.probe(to: peer))?.echo == true)
        #expect(mac.receive(phone.probe(to: peer), from: phoneAddress) == .confirmed)
    }

    @Test func aProbeFromAnUnlistedAddressIsAnsweredThere() {
        var session = Punch.Session(nonce: nonce, role: .mac, targets: [Candidate(.mapped, peer)])
        let real = HostPort(host: "203.0.113.9", port: 4999)!
        #expect(session.receive(Punch.Probe(nonce: nonce, role: .phone, echo: false).encoded, from: real) == .reply)
        #expect(session.targets == [peer, real])
    }

    @Test func peersLearnedFromProbesAreCapped() {
        var session = Punch.Session(nonce: nonce, role: .mac, targets: [])
        for port in 1...100 { _ = session.receive(Punch.Probe(nonce: nonce, role: .phone, echo: false).encoded, from: HostPort(host: "203.0.113.9", port: UInt16(port))!) }
        #expect(session.targets.count == Punch.maxTargets)
    }

    @Test func probesGoOutEveryQuarterSecondForTheWindow() {
        let ticks = Punch.schedule(window: Punch.phoneWindow)
        #expect(ticks.count == 40 && ticks.first == 0 && ticks.last == 9.75)
        #expect(zip(ticks, ticks.dropFirst()).allSatisfy { abs($1 - $0 - Punch.interval) < 1e-9 })
        #expect(Punch.schedule(window: Punch.macWindow).count == 120 && Punch.macWindow > Punch.phoneWindow)
        #expect(Punch.schedule(window: 0).isEmpty && Punch.schedule(window: -1).isEmpty)
    }

    @Test func thePunchNeedsAValidOfferAndSomewhereToSend() async {
        let sockets = try! PunchSockets()
        #expect(await sockets.punch(PunchInfo(nonce: Data(count: 3), nat: .consistent, candidates: [Candidate(.mapped, peer)]), as: .phone, window: 1) == nil)
        let more = try! PunchSockets()
        #expect(await more.punch(PunchInfo(nat: .consistent, candidates: []), as: .phone, window: 0.5) == nil)
    }
}

@Suite("Direct loopback", .serialized)
struct DirectLoopbackTests {
    /// Two meetings' worth of certificates, each side pinned to the other's.
    private let pair = Pair()

    private struct Pair {
        let phone: DirectTrust, mac: DirectTrust
        init() {
            let (a, b) = (try! DirectIdentity(), try! DirectIdentity())
            (phone, mac) = (DirectTrust(identity: a, peer: b.fingerprint), DirectTrust(identity: b, peer: a.fingerprint))
        }
    }

    /// Two sockets on this machine that probe each other the way two NATed peers would, then a QUIC stream between the same two ports.
    private func punched(nonce: Data) async throws -> (phone: Punched, mac: Punched) {
        let phone = try PunchSockets(), mac = try PunchSockets()
        let phoneSession = Punch.Session(nonce: nonce, role: .phone, targets: [Candidate(.host, HostPort(host: "127.0.0.1", port: mac.port)!)])
        let macSession = Punch.Session(nonce: nonce, role: .mac, targets: [Candidate(.host, HostPort(host: "127.0.0.1", port: phone.port)!)])
        async let a = phone.run(phoneSession, window: 5)
        async let b = mac.run(macSession, window: 5)
        let (p, m) = await (a, b)
        return (try #require(p), try #require(m))
    }

    private func read(_ connection: NWConnection, count: Int) async throws -> Data {
        var got = Data()
        while got.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? DirectError.closed) }
                }
            }
            got += chunk
        }
        return got
    }

    private func write(_ connection: NWConnection, _ data: Data) async {
        await withCheckedContinuation { continuation in connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() }) }
    }

    @Test func probesFindEachOtherAndTheStreamCarriesFramesBothWays() async throws {
        let nonce = PunchInfo.newNonce()
        let (phonePath, macPath) = try await punched(nonce: nonce)
        #expect(phonePath.remote.port == macPath.port && macPath.remote.port == phonePath.port)

        let listener = try await Direct.listen(macPath, nonce: nonce, trust: pair.mac)
        defer { listener.cancel() }
        let phone = try await Direct.connect(phonePath, nonce: nonce, trust: pair.phone)
        defer { phone.cancel() }

        let hello = Framing.encode(Data("hello mac".utf8))
        await write(phone, hello)
        let mac = try await listener.accept()
        mac.start(queue: .global())
        defer { mac.cancel() }
        var decoder = FrameDecoder(maxLength: Framing.limit)
        #expect(try decoder.push(try await read(mac, count: hello.count)) == [Data("hello mac".utf8)])

        let big = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        await write(mac, Framing.encode(big))
        var received = FrameDecoder(maxLength: Framing.limit)
        var frames: [Data] = []
        while frames.isEmpty { frames = try received.push(try await read(phone, count: 1)) }
        #expect(frames == [big])
    }

    @Test func aHandshakeThatDoesNotNameTheNonceNeverGetsAStream() async throws {
        let nonce = PunchInfo.newNonce()
        let (phonePath, macPath) = try await punched(nonce: nonce)
        let listener = try await Direct.listen(macPath, nonce: nonce, trust: pair.mac)
        defer { listener.cancel() }
        await #expect(throws: DirectError.timeout) { try await Direct.connect(phonePath, nonce: PunchInfo.newNonce(), trust: pair.phone, window: 1.5) }
        await #expect(throws: DirectError.timeout) { try await listener.accept(window: 0.5) }
    }

    @Test func aPhoneThatStartsBeforeTheListenerStillGetsThroughByTryingAgain() async throws {
        let nonce = PunchInfo.newNonce()
        let (phonePath, macPath) = try await punched(nonce: nonce)
        async let phone = Direct.connect(phonePath, nonce: nonce, trust: pair.phone)
        try await Task.sleep(for: .seconds(1.2))
        let listener = try await Direct.listen(macPath, nonce: nonce, trust: pair.mac)
        defer { listener.cancel() }
        let connection = try await phone
        connection.cancel()
    }

    @Test func aListenerOpenedByACancelledTaskEndsAtOnceAndLeavesItsPortFree() async throws {
        let sockets = try PunchSockets()
        let path = Punched(port: sockets.port, remote: HostPort(host: "127.0.0.1", port: 1)!)
        sockets.close()
        let open = Task { try await Direct.listen(path, nonce: PunchInfo.newNonce(), trust: pair.mac) }
        open.cancel()
        await #expect(throws: (any Error).self) { try await open.value }
        let again = try await Direct.listen(path, nonce: PunchInfo.newNonce(), trust: pair.mac)
        again.cancel()
    }

    @Test func aListenerThatHearsNothingGivesUp() async throws {
        let sockets = try PunchSockets()
        let port = sockets.port
        sockets.close()
        let listener = try await Direct.listen(Punched(port: port, remote: HostPort(host: "127.0.0.1", port: 1)!), nonce: PunchInfo.newNonce(), trust: pair.mac)
        await #expect(throws: DirectError.timeout) { try await listener.accept(window: 0.3) }
    }

    @Test func gatheringOnThisMachineNeverHangsAndKeepsItsPort() async throws {
        let sockets = try PunchSockets()
        let started = ContinuousClock.now
        let found = await sockets.gather(servers: [Stun.Server(host: "stun.invalid", port: 3478)])
        #expect(ContinuousClock.now - started < .seconds(6))
        #expect(found.nat == .unknown && found.candidates.allSatisfy { $0.kind == .host && $0.address.port == sockets.port })
    }

    @Test func aPeerWhoseCertificateIsNotTheOneNamedIsRefusedInTheTlsHandshake() async throws {
        let nonce = PunchInfo.newNonce()
        let (phonePath, macPath) = try await punched(nonce: nonce)
        let listener = try await Direct.listen(macPath, nonce: nonce, trust: pair.mac)
        defer { listener.cancel() }
        let stranger = DirectTrust(identity: try DirectIdentity(), peer: pair.phone.peer)
        let connection = try? await Direct.connect(phonePath, nonce: nonce, trust: stranger, window: 2)
        defer { connection?.cancel() }
        if let connection { await write(connection, Framing.encode(Data("hello mac".utf8))) }
        await #expect(throws: DirectError.timeout) { try await listener.accept(window: 1.5) }
    }

    @Test func aMacWhoseCertificateIsNotTheOneNamedIsRefusedByThePhone() async throws {
        let nonce = PunchInfo.newNonce()
        let (phonePath, macPath) = try await punched(nonce: nonce)
        let impostor = DirectTrust(identity: try DirectIdentity(), peer: pair.mac.peer)
        let listener = try await Direct.listen(macPath, nonce: nonce, trust: impostor)
        defer { listener.cancel() }
        await #expect(throws: DirectError.timeout) { try await Direct.connect(phonePath, nonce: nonce, trust: pair.phone, window: 2) }
    }

    @Test func eachMeetingMakesItsOwnCertificate() throws {
        let (a, b) = (try DirectIdentity(), try DirectIdentity())
        #expect(a.fingerprint.count == 32 && a.fingerprint != b.fingerprint)
    }
}
