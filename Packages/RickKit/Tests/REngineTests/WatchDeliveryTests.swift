import Foundation
import Testing
import RHome
import RStore
@testable import REngine

private let noon = try! Date("2026-12-04T12:00:00Z", strategy: .iso8601)

/// A watch as the store keeps it, with the last news it sent.
private func watch(lastMatter: String? = nil) async throws -> AgendaItem {
    let database = try RickDatabase.inMemory()
    let agenda = AgendaStore(writer: database.writer)
    let item = try await agenda.add(AgendaDraft(kind: .watch, title: "Flight price", note: "Tell me when it drops", cadence: .every(seconds: 3600), zone: "UTC"), now: noon)
    guard let lastMatter, let slot = item.nextAt, let run = try await agenda.claim(item.id, slot: slot, attempt: 0, now: slot) else { return item }
    try await agenda.finish(run: run.id, state: .finished, outcome: .progress, note: "", costUSD: 0, matter: lastMatter, now: slot)
    return try #require(try await agenda.item(item.id))
}

struct WatchDeliveryTests {
    @Test func noChangeNeverPings() async throws {
        let item = try await watch()
        #expect(WatchDelivery.suggestion(for: item, task: "t1", outcome: .noChange, summary: "Same as before", matter: "x", sentToday: 0, volume: .high) == nil)
    }

    @Test func theSameMatterPingsOnceAndNewNewsPingsAgain() async throws {
        let item = try await watch(lastMatter: "price-412")
        #expect(WatchDelivery.suggestion(for: item, task: "t1", outcome: .progress, summary: "Still 412", matter: "price-412", sentToday: 0, volume: .normal) == nil)
        let fresh = try #require(WatchDelivery.suggestion(for: item, task: "t1", outcome: .progress, summary: "Down to 380", matter: "price-380", sentToday: 0, volume: .normal))
        #expect(fresh.kind == .watch && fresh.title == "Flight price" && fresh.detail == "Down to 380" && fresh.links.taskId == "t1" && fresh.audience == .fyi)
    }

    @Test func aMissingMatterIsTheSummaryHashedSoRewordedSpacingIsTheSameNews() {
        let one = WatchDelivery.matter(nil, summary: "Price  dropped\nto 380")
        #expect(one == WatchDelivery.matter("  ", summary: "price dropped to 380") && one.count == 64)
        #expect(one != WatchDelivery.matter(nil, summary: "Price dropped to 370"))
        #expect(WatchDelivery.matter(" price-380 ", summary: "anything") == "price-380")
    }

    @Test func theDailyCapFollowsTheVolume() async throws {
        let item = try await watch()
        for (volume, cap) in [(ProactiveVolume.off, 0), (.low, 3), (.normal, 6), (.high, 12)] {
            #expect(WatchDelivery.dailyCap(volume) == cap)
            #expect(WatchDelivery.suggestion(for: item, task: "t1", outcome: .done, summary: "Booked", matter: "m", sentToday: cap, volume: volume) == nil, "\(volume) stops at \(cap)")
            if cap > 0 { #expect(WatchDelivery.suggestion(for: item, task: "t1", outcome: .done, summary: "Booked", matter: "m", sentToday: cap - 1, volume: volume) != nil) }
        }
    }

    @Test func attentionAndBlockedNeedThePersonAndTheRestAreForTheirInformation() async throws {
        let item = try await watch()
        for (outcome, audience) in [(WatchOutcome.needsAttention, Suggestion.Audience.needsYou), (.blocked, .needsYou), (.progress, .fyi), (.done, .fyi)] {
            #expect(WatchDelivery.suggestion(for: item, task: "t1", outcome: outcome, summary: "s", matter: "m-\(outcome)", sentToday: 0, volume: .normal)?.audience == audience)
        }
    }
}
