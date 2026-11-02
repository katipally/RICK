import Foundation
import Testing
@testable import RLink

struct PhoneTests {
    @Test func theLinkNamesTheModeAndNoLinkIsOffline() {
        #expect(ConnectionMode.select(direct: .lan) == .nearby)
        #expect(ConnectionMode.select(direct: .tailscale) == .tailscale)
        #expect(ConnectionMode.select(direct: .direct) == .direct)
        #expect(ConnectionMode.select(direct: nil) == .offline)
    }

    @Test func backoffDoublesCapsAndResets() {
        var backoff = Backoff(base: 1, cap: 30)
        #expect((0..<7).map { _ in backoff.next(jitter: 1) } == [1, 2, 4, 8, 16, 30, 30])
        backoff.reset()
        #expect(backoff.next(jitter: 1.2) == 1.2)
        var many = Backoff()
        for _ in 0..<500 { _ = many.next(jitter: 1) }
        #expect(many.next(jitter: 1) == 30)
    }

    @Test func parsesManualAddresses() {
        #expect(Endpoint.parse("mac.local") == Endpoint(host: "mac.local", port: 6768, kind: .lan))
        #expect(Endpoint.parse("mac.local", known: [Endpoint(host: "10.0.0.2", port: 51234, kind: .lan)]) == Endpoint(host: "mac.local", port: 51234, kind: .lan))
        #expect(Endpoint.parse(" 192.168.1.5:7000 ") == Endpoint(host: "192.168.1.5", port: 7000, kind: .lan))
        #expect(Endpoint.parse("100.101.2.3")?.kind == .tailscale)
        #expect(Endpoint.parse("100.200.2.3")?.kind == .lan)
        #expect(Endpoint.parse("studio.tail1234.ts.net:6768")?.kind == .tailscale)
        #expect(Endpoint.parse("[fd7a:115c::1]:6768") == Endpoint(host: "fd7a:115c::1", port: 6768, kind: .lan))
        #expect(Endpoint.parse("fd7a:115c::1") == Endpoint(host: "fd7a:115c::1", port: 6768, kind: .lan))
        for bad in ["", "   ", "host:0", "host:99999", "two words", ":6768", "[::1]x"] { #expect(Endpoint.parse(bad) == nil, "\(bad)") }
    }

    @Test func aTypedHostWithoutAPortTakesTheMacsLatest() {
        let lan = Endpoint(host: "mac.local", port: 51000, kind: .lan)
        let tailscale = Endpoint(host: "100.64.0.2", port: 52000, kind: .tailscale)
        #expect(Address("mac.local")?.port == nil)
        #expect(Address("[fd7a::1]:7000")?.port == 7000)
        #expect(Address("mac.local")?.endpoint(known: [tailscale, lan]) == Endpoint(host: "mac.local", port: 51000, kind: .lan))
        #expect(Address("studio.tail1.ts.net")?.endpoint(known: [lan, tailscale]) == Endpoint(host: "studio.tail1.ts.net", port: 51000, kind: .tailscale))
        #expect(Address("mac.local:7000")?.endpoint(known: [lan]).port == 7000)
        #expect(Address("mac.local")?.endpoint(known: []).port == 6768)
        #expect(Address("host:0") == nil)
    }

    @Test func triesLocalNetworkFirstWithoutDuplicates() {
        let ts = Endpoint(host: "100.1.1.1", port: 6768, kind: .tailscale)
        let lan = Endpoint(host: "10.0.0.2", port: 6768, kind: .lan)
        #expect([ts, lan, ts, lan].inTryOrder == [lan, ts])
        #expect([Endpoint]().inTryOrder.isEmpty)
    }
}

@Test func everyMentionGroupRoundTripsAndEarlierOnesKeepTheirNames() throws {
    for group in LinkMention.Group.allCases {
        let row = LinkMention(group: group, title: "t", insert: "i")
        #expect(try JSONDecoder().decode(LinkMention.self, from: JSONEncoder().encode(row)) == row)
    }
    #expect(LinkMention.Group.allCases.map(\.rawValue) == ["files", "skills", "attachments", "apps", "people", "photos", "windows"])
}
