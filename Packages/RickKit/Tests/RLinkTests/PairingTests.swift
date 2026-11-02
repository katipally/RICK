import Foundation
import Testing
@testable import RLink

@Suite struct PairingTests {
    @Test func payloadSurvivesTheQRLink() throws {
        let key = Identity().publicKey, offer = PairingOffer(), id = UUID()
        let payload = PairingPayload(macID: id, macPublicKey: key, endpoints: [Endpoint(host: "192.168.1.20", port: 51234, kind: .lan)], offer: offer)
        #expect(payload.link.hasPrefix("rick://pair/"))
        let back = try PairingPayload(text: payload.link)
        #expect(back.macID == id && back.macPublicKey == key && back.secret == offer.secret && back.endpoints == payload.endpoints)
    }

    @Test func theDirectKindNeverReachesTheLink() throws {
        let payload = PairingPayload(macID: UUID(), macPublicKey: Identity().publicKey, endpoints: [Endpoint(host: "1.2.3.4", port: 9, kind: .direct)], offer: PairingOffer())
        #expect(try PairingPayload(text: payload.link).endpoints.isEmpty)
    }

    @Test func foreignAndDamagedTextIsRejected() {
        for text in ["", "https://example.com", "faber://pair/AAAA", "rick://pair/", "rick://pair/AAAA", "rick://pair/!!!!"] {
            #expect(throws: LinkError.self) { try PairingPayload(text: text) }
        }
        #expect(PairingPayload.looksLike("RICK://pair/x") && !PairingPayload.looksLike("faber://pair/x"))
    }

    @Test func offersExpireAndLockAfterWrongTries() {
        let now = Date(timeIntervalSince1970: 1_000)
        var offer = PairingOffer(now: now)
        #expect(offer.isOpen(at: now) && !offer.isOpen(at: now.addingTimeInterval(PairingOffer.lifetime)))
        for _ in 0..<PairingOffer.attempts { offer.recordFailure() }
        #expect(!offer.isOpen(at: now))
    }

    @Test func aBookRefusesAKnownIdWithAnotherKey() {
        var book = DeviceBook()
        let id = UUID(), key = Identity().publicKey
        #expect(book.register(id: id, name: "A", publicKey: key) != nil)
        #expect(book.register(id: id, name: "B", publicKey: Identity().publicKey) == nil)
        #expect(book.register(id: id, name: "C", publicKey: key)?.name == "C")
        book.revoke(id)
        #expect(book.devices.isEmpty)
    }
}
