import Foundation
import Testing
@testable import RLink

private struct Pair {
    let mac = Identity()
    let phone = Identity()
    let deviceID = UUID()

    func paired() throws -> (client: SecureChannel, server: SecureChannel) {
        let client = ClientHandshake(device: phone, deviceID: deviceID, name: "Phone", macPublicKey: mac.publicKey)
        let (reply, server) = try ServerHandshake.accept(client.hello, mac: mac, trust: .paired(devicePublicKey: phone.publicKey))
        return (try client.finish(reply), server)
    }
}

@Suite("Handshake")
struct HandshakeTests {
    @Test func bothDirectionsCarryMessages() throws {
        var (client, server) = try Pair().paired()
        let toMac = try server.open(try client.seal(Data("hi mac".utf8)))
        let toPhone = try client.open(try server.seal(Data("hi phone".utf8)))
        #expect(toMac == Data("hi mac".utf8) && toPhone == Data("hi phone".utf8))
        #expect(client.sessionID == server.sessionID && client.sessionID.count == 32)
    }

    @Test func eachHandshakeGetsFreshKeys() throws {
        let pair = Pair()
        var a = try pair.paired().client
        var b = try pair.paired().client
        let sealedA = try a.seal(Data("same".utf8)), sealedB = try b.seal(Data("same".utf8))
        #expect(a.sessionID != b.sessionID && sealedA != sealedB)
    }

    @Test func aDifferentKeyThanTheRegisteredOneIsRefused() throws {
        let pair = Pair()
        let impostor = ClientHandshake(device: Identity(), deviceID: pair.deviceID, name: "Phone", macPublicKey: pair.mac.publicKey)
        #expect(throws: LinkError.untrusted) { try ServerHandshake.accept(impostor.hello, mac: pair.mac, trust: .paired(devicePublicKey: pair.phone.publicKey)) }
    }

    @Test func aPhoneThatKnowsTheWrongMacCannotReadTheReply() throws {
        let pair = Pair()
        let client = ClientHandshake(device: pair.phone, deviceID: pair.deviceID, name: "Phone", macPublicKey: Identity().publicKey)
        let (reply, server) = try ServerHandshake.accept(client.hello, mac: pair.mac, trust: .paired(devicePublicKey: pair.phone.publicKey))
        var wrong = try client.finish(reply)
        var real = server
        #expect(throws: LinkError.authentication) { try wrong.open(try real.seal(Data("secret".utf8))) }
    }

    @Test func pairingNeedsTheOneTimeSecret() throws {
        let mac = Identity(), phone = Identity(), secret = Data.random(32)
        let good = ClientHandshake(device: phone, deviceID: UUID(), name: "Phone", macPublicKey: mac.publicKey, pairingSecret: secret)
        let (goodReply, goodServer) = try ServerHandshake.accept(good.hello, mac: mac, trust: .pairing(secret: secret))
        var goodClient = try good.finish(goodReply), server = goodServer
        let opened = try server.open(try goodClient.seal(Data("hello".utf8)))
        #expect(opened == Data("hello".utf8))

        let bad = ClientHandshake(device: phone, deviceID: UUID(), name: "Phone", macPublicKey: mac.publicKey, pairingSecret: Data.random(32))
        let (badReply, badServer) = try ServerHandshake.accept(bad.hello, mac: mac, trust: .pairing(secret: secret))
        var badClient = try bad.finish(badReply), refusing = badServer
        #expect(throws: LinkError.authentication) { try refusing.open(try badClient.seal(Data("hello".utf8))) }
    }

    @Test func modesCannotBeMixed() throws {
        let mac = Identity(), phone = Identity()
        let pairing = ClientHandshake(device: phone, deviceID: UUID(), name: "P", macPublicKey: mac.publicKey, pairingSecret: Data.random(32))
        #expect(throws: LinkError.untrusted) { try ServerHandshake.accept(pairing.hello, mac: mac, trust: .paired(devicePublicKey: phone.publicKey)) }
        let paired = ClientHandshake(device: phone, deviceID: UUID(), name: "P", macPublicKey: mac.publicKey)
        #expect(throws: LinkError.untrusted) { try ServerHandshake.accept(paired.hello, mac: mac, trust: .pairing(secret: Data.random(32))) }
    }

    @Test func tamperedHelloChangesTheKeys() throws {
        let pair = Pair()
        let client = ClientHandshake(device: pair.phone, deviceID: pair.deviceID, name: "Phone", macPublicKey: pair.mac.publicKey)
        var altered = client.hello
        altered.name = "Evil"
        let (reply, server) = try ServerHandshake.accept(altered, mac: pair.mac, trust: .paired(devicePublicKey: pair.phone.publicKey))
        var c = try client.finish(reply), s = server
        #expect(throws: LinkError.authentication) { try s.open(try c.seal(Data("x".utf8))) }
    }

    @Test func versionAndShapeAreChecked() throws {
        #expect(protocolVersion == 1)
        let pair = Pair()
        var hello = ClientHandshake(device: pair.phone, deviceID: pair.deviceID, name: "P", macPublicKey: pair.mac.publicKey).hello
        hello.version = protocolVersion - 1
        #expect(throws: LinkError.unsupportedVersion) { try ServerHandshake.accept(hello, mac: pair.mac, trust: .paired(devicePublicKey: pair.phone.publicKey)) }
        hello.version = protocolVersion + 1
        #expect(throws: LinkError.unsupportedVersion) { try ServerHandshake.accept(hello, mac: pair.mac, trust: .paired(devicePublicKey: pair.phone.publicKey)) }
        hello.version = protocolVersion
        hello.ephemeral = Data(count: 5)
        #expect(throws: LinkError.malformed) { try ServerHandshake.accept(hello, mac: pair.mac, trust: .paired(devicePublicKey: pair.phone.publicKey)) }
    }
}

@Suite("SecureChannel")
struct SecureChannelTests {
    @Test func aFlippedBitIsCaughtAndDoesNotAdvanceTheStream() throws {
        var (client, server) = try Pair().paired()
        let good = try client.seal(Data("one".utf8))
        var bad = good
        bad[bad.count - 1] ^= 1
        #expect(throws: LinkError.authentication) { try server.open(bad) }
        let opened = try server.open(good)
        #expect(opened == Data("one".utf8))
    }

    @Test func aReplayedFrameIsRefused() throws {
        var (client, server) = try Pair().paired()
        let frame = try client.seal(Data("approve".utf8))
        _ = try server.open(frame)
        #expect(throws: LinkError.replay) { try server.open(frame) }
    }

    @Test func aDroppedOrReorderedFrameIsRefused() throws {
        var (client, server) = try Pair().paired()
        let first = try client.seal(Data("1".utf8)), second = try client.seal(Data("2".utf8))
        #expect(throws: LinkError.replay) { try server.open(second) }
        let one = try server.open(first), two = try server.open(second)
        #expect(one == Data("1".utf8) && two == Data("2".utf8))
    }

    @Test func eachDirectionHasItsOwnKey() throws {
        var (client, server) = try Pair().paired()
        // A frame reflected back at its sender must not open: the two directions never share a key.
        let fromClient = try client.seal(Data("x".utf8))
        #expect(throws: LinkError.authentication) { try client.open(fromClient) }
        let fromServer = try server.seal(Data("y".utf8))
        #expect(throws: LinkError.authentication) { try server.open(fromServer) }
    }

    @Test func aFrameFromAnotherSessionDoesNotOpen() throws {
        let pair = Pair()
        var a = try pair.paired().client
        var other = try pair.paired().server
        #expect(throws: LinkError.authentication) { try other.open(try a.seal(Data("x".utf8))) }
    }

    @Test func shortInputIsMalformed() throws {
        var (_, server) = try Pair().paired()
        #expect(throws: LinkError.malformed) { try server.open(Data(count: 10)) }
    }
}

@Suite("Frames")
struct FrameTests {
    @Test func roundTripsAcrossArbitrarySplits() throws {
        let payloads = [Data("a".utf8), Data(), Data(repeating: 7, count: 3000)]
        let stream = payloads.map(Framing.encode).reduce(Data(), +)
        var decoder = FrameDecoder(maxLength: Framing.limit)
        var got: [Data] = []
        for chunk in stride(from: 0, to: stream.count, by: 5).map({ stream[$0..<min($0 + 5, stream.count)] }) { got += try decoder.push(Data(chunk)) }
        #expect(got == payloads)
    }

    @Test func manyFramesInOneChunk() throws {
        var decoder = FrameDecoder(maxLength: 100)
        let stream = (0..<50).map { Framing.encode(Data([UInt8($0)])) }.reduce(Data(), +)
        #expect(try decoder.push(stream).map { $0[$0.startIndex] } == (0..<50).map(UInt8.init))
    }

    @Test func anAnnouncedOversizeLengthIsRefusedBeforeItsBodyArrives() {
        var decoder = FrameDecoder(maxLength: Framing.handshakeLimit)
        #expect(throws: LinkError.oversized) { try decoder.push(Data([0x7f, 0xff, 0xff, 0xff])) }
    }

    @Test func aHalfHeaderWaits() throws {
        var decoder = FrameDecoder()
        let early = try decoder.push(Data([0, 0])), done = try decoder.push(Data([0, 1, 9]))
        #expect(early.isEmpty && done == [Data([9])])
    }
}
