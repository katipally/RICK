import Foundation
import Testing
@testable import RLink

private struct Pair {
    let mac = LinkIdentity()
    let secret = Data.random(32)

    func client(secret: Data? = nil, macKey: Data? = nil, name: String = "Phone") -> ClientHandshake {
        ClientHandshake(linkSecret: secret ?? self.secret, macPublicKey: macKey ?? mac.publicKey, deviceID: "phone-1", name: name)
    }

    func connect(_ client: ClientHandshake, hello: ClientHello? = nil, reply tamper: (inout ServerHello) -> Void = { _ in }) throws -> (client: SecureChannel, server: SecureChannel) {
        var (reply, server) = try ServerHandshake.accept(hello ?? client.hello, mac: mac, linkSecret: secret)
        tamper(&reply)
        return (try client.finish(reply), server)
    }

    func connect() throws -> (client: SecureChannel, server: SecureChannel) { try connect(client()) }
}

struct HandshakeTests {
    private let pair = Pair()

    @Test func bothSidesDeriveMatchingKeysInBothDirections() throws {
        var (client, server) = try pair.connect()
        #expect(try server.open(try client.seal(Data("to mac".utf8))) == Data("to mac".utf8))
        #expect(try client.open(try server.seal(Data("to phone".utf8))) == Data("to phone".utf8))
        #expect(client.sessionID == server.sessionID && client.sessionID.count == 32)
    }

    @Test func eachHandshakeGetsFreshKeys() throws {
        var a = try pair.connect().client, b = try pair.connect().client
        #expect(a.sessionID != b.sessionID)
        #expect(try a.seal(Data("same".utf8)) != b.seal(Data("same".utf8)))
    }

    @Test func aWrongLinkSecretCannotOpenTheMacsFrames() throws {
        var (client, server) = try pair.connect(pair.client(secret: Data.random(32)))
        #expect(throws: LinkError.authentication) { try server.open(try client.seal(Data("x".utf8))) }
        #expect(throws: LinkError.authentication) { try client.open(try server.seal(Data("x".utf8))) }
    }

    @Test func aPhoneThatKnowsTheWrongMacKeyCannotOpenTheMacsFrames() throws {
        var (client, server) = try pair.connect(pair.client(macKey: LinkIdentity().publicKey))
        #expect(throws: LinkError.authentication) { try client.open(try server.seal(Data("x".utf8))) }
    }

    @Test func aTamperedHelloChangesTheKeys() throws {
        for tamper: (inout ClientHello) -> Void in [{ $0.name = "Evil" }, { $0.deviceID = "other" }, { $0.nonce = Data.random(32) }] {
            let client = pair.client()
            var hello = client.hello
            tamper(&hello)
            var (c, s) = try pair.connect(client, hello: hello)
            #expect(throws: LinkError.authentication) { try s.open(try c.seal(Data("x".utf8))) }
        }
    }

    @Test func aTamperedReplyChangesTheKeys() throws {
        for tamper: (inout ServerHello) -> Void in [{ $0.nonce = Data.random(32) }, { $0.ephemeral = LinkIdentity().publicKey }] {
            var (c, s) = try pair.connect(pair.client(), reply: tamper)
            #expect(throws: LinkError.authentication) { try s.open(try c.seal(Data("x".utf8))) }
        }
    }

    @Test func aHelloOfAnotherVersionOrShapeIsRefused() {
        let hello = pair.client().hello
        func accept(_ edit: (inout ClientHello) -> Void) throws {
            var h = hello
            edit(&h)
            _ = try ServerHandshake.accept(h, mac: pair.mac, linkSecret: pair.secret)
        }
        #expect(throws: LinkError.unsupportedVersion) { try accept { $0.version = linkVersion + 1 } }
        #expect(throws: LinkError.malformed) { try accept { $0.ephemeral = Data(count: 5) } }
        #expect(throws: LinkError.malformed) { try accept { $0.nonce = Data() } }
        #expect(throws: LinkError.malformed) { try accept { $0.deviceID = String(repeating: "a", count: 65) } }
        #expect(throws: LinkError.malformed) { try accept { $0.name = String(repeating: "a", count: ClientHello.nameLimit + 1) } }
    }

    @Test func aReplyOfAnotherVersionIsRefusedByThePhone() throws {
        let client = pair.client()
        var (reply, _) = try ServerHandshake.accept(client.hello, mac: pair.mac, linkSecret: pair.secret)
        reply.version += 1
        #expect(throws: LinkError.unsupportedVersion) { try client.finish(reply) }
    }

    @Test func aLongDeviceNameIsCutToWholeCharactersAndStillConnects() throws {
        let long = String(repeating: "é", count: 200)
        let client = pair.client(name: long)
        #expect(client.hello.name.utf8.count <= ClientHello.nameLimit && client.hello.name.allSatisfy { $0 == "é" })
        var (c, s) = try pair.connect(client)
        #expect(try s.open(try c.seal(Data("x".utf8))) == Data("x".utf8))
    }
}

struct SecureChannelTests {
    @Test func aReplayedFrameIsRefused() throws {
        var (client, server) = try Pair().connect()
        let frame = try client.seal(Data("approve".utf8))
        _ = try server.open(frame)
        #expect(throws: LinkError.replay) { try server.open(frame) }
    }

    @Test func aDroppedOrReorderedFrameIsRefusedAndDoesNotAdvanceTheStream() throws {
        var (client, server) = try Pair().connect()
        let first = try client.seal(Data("1".utf8)), second = try client.seal(Data("2".utf8))
        #expect(throws: LinkError.replay) { try server.open(second) }
        #expect(try server.open(first) == Data("1".utf8))
        #expect(try server.open(second) == Data("2".utf8))
    }

    @Test func aFlippedBitIsCaughtAndDoesNotAdvanceTheStream() throws {
        var (client, server) = try Pair().connect()
        let good = try client.seal(Data("one".utf8))
        var bad = good
        bad[bad.count - 1] ^= 1
        #expect(throws: LinkError.authentication) { try server.open(bad) }
        #expect(try server.open(good) == Data("one".utf8))
    }

    @Test func eachDirectionHasItsOwnKey() throws {
        var (client, server) = try Pair().connect()
        #expect(throws: LinkError.authentication) { try client.open(try client.seal(Data("x".utf8))) }
        #expect(throws: LinkError.authentication) { try server.open(try server.seal(Data("y".utf8))) }
    }

    @Test func aFrameFromAnotherSessionDoesNotOpen() throws {
        let pair = Pair()
        var a = try pair.connect().client, other = try pair.connect().server
        #expect(throws: LinkError.authentication) { try other.open(try a.seal(Data("x".utf8))) }
    }

    @Test func inputShorterThanTheOverheadIsMalformed() throws {
        var (_, server) = try Pair().connect()
        #expect(throws: LinkError.malformed) { try server.open(Data(count: SecureChannel.overhead - 1)) }
    }
}
