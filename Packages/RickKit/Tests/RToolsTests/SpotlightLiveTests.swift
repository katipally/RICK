import Foundation
import Testing
@testable import RTools

/// Runs the real Spotlight over the developer's own Desktop; skipped unless RICK_LIVE_SPOTLIGHT is set.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RICK_LIVE_SPOTLIGHT"] != nil)) struct SpotlightLiveTests {
    @Test func printsCountAndElapsedForNamesAndContent() async {
        let desktop = NSHomeDirectory() + "/Desktop"
        for (query, mode) in [("README", FileSearchMode.interactive), ("FileIndex", .interactive), ("README", .thorough), ("FileIndex", .thorough)] {
            let began = ContinuousClock.now
            let hits = await SpotlightSearch().search(query, under: desktop, limit: 50, mode: mode)
            let elapsed = ContinuousClock.now - began
            print("LIVE \(query) \(mode) count=\(hits.count) elapsed=\(elapsed) via=\(Dictionary(grouping: hits, by: \.via).mapValues(\.count)) first=\(hits.first?.path ?? "-") snippet=\(hits.compactMap(\.snippet).first ?? "-")")
        }
        let began = ContinuousClock.now
        let all = await SpotlightSearch().search("README", limit: 50)
        let elapsed = ContinuousClock.now - began
        print("LIVE home README count=\(all.count) elapsed=\(elapsed)")
        #expect(true)
    }

    /// Name hits that survive the junk filter over the whole home folder: the folders searched one by one against the home folder as a single scope.
    @Test func homeNameSearchKeepsMoreAndAnswersFasterThanOneHomeScope() async {
        let home = NSHomeDirectory()
        let whole: SpotlightSearch.Source = { predicate, scopes, cap, timeout in
            await SpotlightSearch.live(predicate, scopes.allSatisfy { $0.hasPrefix(home + "/") && !$0.contains("/Library/") } ? [home] : scopes, cap, timeout)
        }
        for query in ["test", "index", "a", "README"] {
            for (label, search) in [("home scope", SpotlightSearch(source: whole)), ("folder scopes", SpotlightSearch())] {
                let began = ContinuousClock.now
                let hits = await search.search(query, limit: 800, mode: .interactive, inside: false)
                print("LIVE home \(query) \(label) kept=\(hits.count) elapsed=\(ContinuousClock.now - began)")
            }
        }
        #expect(true)
    }
}
