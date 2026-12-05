import Foundation
import Testing
@testable import RCore

struct PriceTableTests {
    @Test func theLongestMatchingPrefixWins() throws {
        let five = try #require(PriceTable.price(for: "anthropic:claude-opus-5", overrides: nil))
        let fiveFive = try #require(PriceTable.price(for: "anthropic:claude-opus-5-5", overrides: nil))
        #expect(five != fiveFive, "claude-opus-5-5 is its own row, not claude-opus-5's")
        #expect(PriceTable.price(for: "anthropic:claude-opus-5-5-20261101", overrides: nil) == fiveFive, "a dated id takes its model's price")
    }

    @Test func anUnknownModelHasNoPriceAndNoCost() {
        #expect(PriceTable.price(for: "someone:mystery-1", overrides: nil) == nil)
        #expect(PriceTable.cost(TurnUsage(input: 1_000), model: "someone:mystery-1", overrides: nil) == nil)
        #expect(PriceTable.price(for: "", overrides: nil) == nil)
    }

    @Test func onDeviceModelsCostNothing() {
        #expect(PriceTable.cost(TurnUsage(input: 50_000, output: 5_000), model: "apple:foundation", overrides: nil) == 0)
        for model in ["apple-local:foundation", "apple-pcc:apple.private-cloud-compute", "apple", "pcc"] {
            #expect(PriceTable.cost(TurnUsage(input: 50_000, output: 5_000), model: model, overrides: nil) == 0, "\(model) is Apple's and costs nothing")
        }
    }

    @Test func theOwnersFileWinsOverTheTable() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(["anthropic:claude-opus-5": Price(input: 1, cacheWrite: 2, cacheRead: 3, output: 4), "someone:mystery": Price(input: 10, cacheWrite: 0, cacheRead: 0, output: 0)]).write(to: url)
        #expect(PriceTable.price(for: "anthropic:claude-opus-5", overrides: url) == Price(input: 1, cacheWrite: 2, cacheRead: 3, output: 4))
        #expect(PriceTable.cost(TurnUsage(input: 1_000_000, cacheWrite: 1_000_000, cacheRead: 1_000_000, output: 1_000_000), model: "anthropic:claude-opus-5", overrides: url) == 10)
        #expect(PriceTable.cost(TurnUsage(input: 500_000), model: "someone:mystery-2", overrides: url) == 5)
        #expect(PriceTable.price(for: "anthropic:claude-opus-4-8", overrides: url) != nil, "a model the file does not name keeps the table's price")
    }

    @Test func aBrokenOwnersFileIsIgnored() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{ not json".utf8).write(to: url)
        #expect(PriceTable.price(for: "anthropic:claude-opus-5", overrides: url) == PriceTable.price(for: "anthropic:claude-opus-5", overrides: nil))
    }
}
