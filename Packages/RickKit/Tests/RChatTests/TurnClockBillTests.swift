import Foundation
import RCore
import RHome
import Testing
@testable import RChat

/// A request outside the loop's rounds, a provider's web search, counts against the same token limits as the rounds, once.
@Test func aBilledSearchCountsOnceAgainstTheTurnTheDayAndTheTurnItRunsInside() {
    let ledger = TokenLedger(url: nil)
    let outer = TurnClock()
    outer.meter(TokenAllowance(turn: 10_000, day: 1_000_000, ledger: ledger))
    let inner = TurnClock(parent: outer)
    inner.bill(TurnUsage(input: 6_039, cacheRead: 1_000, output: 931))
    #expect(ledger.today().used == 7_970, "the day counts it once, at the outermost turn")
    #expect(outer.usage == TurnUsage(input: 6_039, cacheRead: 1_000, output: 931) && inner.usage == outer.usage)
    #expect(outer.tokenLimit == nil)
    outer.bill(TurnUsage(input: 2_100))
    #expect(outer.tokenLimit == .tokens, "the search tokens pushed the turn past its limit")
    #expect(TurnUsage(input: 1, cacheWrite: 2, cacheRead: 3, output: 4).total == 10)
}
