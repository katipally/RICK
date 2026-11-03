@testable import Rick
import RTools
import Synchronization
import XCTest

final class MentionTests: XCTestCase {
    private func item(_ group: MentionItem.Group, _ title: String) -> MentionItem {
        MentionItem(group: group, title: title, detail: "/x/\(title)")
    }

    func testTheTokenAtTheEndOfTheDraftTriggers() {
        XCTAssertEqual(MentionTrigger.parse("@"), MentionTrigger(head: "", query: ""))
        XCTAssertEqual(MentionTrigger.parse("open the @saf"), MentionTrigger(head: "open the ", query: "saf"))
        XCTAssertEqual(MentionTrigger.parse("first line\n@ro"), MentionTrigger(head: "first line\n", query: "ro"))
    }

    func testAnEmailOrAPlainWordNeverTriggers() {
        XCTAssertNil(MentionTrigger.parse("mail me at a@b.com"))
        XCTAssertNil(MentionTrigger.parse("plain text"))
        XCTAssertNil(MentionTrigger.parse(""))
    }

    func testWhitespaceAfterTheTokenEndsIt() {
        XCTAssertNil(MentionTrigger.parse("@saf "))
        XCTAssertNil(MentionTrigger.parse("@saf and more"))
    }

    func testTheMatchRanksPrefixThenWordStartThenInsideAWord() {
        XCTAssertEqual(MentionMatcher.hit("Safari", "saf")?.rank, 0)
        XCTAssertEqual(MentionMatcher.hit("Visual Studio Code", "studio")?.rank, 1)
        XCTAssertEqual(MentionMatcher.hit("Safari", "fari")?.rank, 2)
        XCTAssertNil(MentionMatcher.hit("Safari", "xyz"))
    }

    func testTheMatchIgnoresCaseAndAccentsAndReportsTheRange() {
        let title = "Café Notes"
        let hit = MentionMatcher.hit(title, "CAFE")
        XCTAssertEqual(hit.map { String(title[$0.range]) }, "Café")
    }

    func testAnEmptyQueryMatchesEverythingWithNoHighlight() {
        XCTAssertEqual(MentionMatcher.hit("Safari", "")?.rank, 0)
        XCTAssertEqual(MentionMatcher.hit("Safari", "")?.range.isEmpty, true)
    }

    func testRowsFollowGroupOrderAndRankWithinEachGroup() {
        let rows = MentionMatcher.rows(for: "saf", in: [
            item(.apps, "Desafio"), item(.skills, "Set safe"), item(.apps, "Safari"), item(.files, "notes.txt"), item(.files, "safe.md"),
        ])
        XCTAssertEqual(rows.map(\.item.group), [.files, .skills, .apps, .apps])
        XCTAssertEqual(rows.map(\.item.title), ["safe.md", "Set safe", "Safari", "Desafio"])
    }

    func testEachGroupShowsAtMostEightRows() {
        let apps = (1...10).map { item(.apps, String(format: "App%02d", $0)) }
        let rows = MentionMatcher.rows(for: "", in: apps)
        XCTAssertEqual(rows.map(\.item.title), (1...8).map { String(format: "App%02d", $0) })
    }

    func testNoMatchesGivesNoRows() {
        XCTAssertTrue(MentionMatcher.rows(for: "zzz", in: [item(.apps, "Safari")]).isEmpty)
    }

    func testReturnAcceptsATypedQueryOrAChosenRowButSendsOnABareAt() {
        XCTAssertTrue(MentionMatcher.returnAccepts(query: "rea", chosen: false))
        XCTAssertTrue(MentionMatcher.returnAccepts(query: "", chosen: true))
        XCTAssertFalse(MentionMatcher.returnAccepts(query: "", chosen: false))
    }

    func testDuplicateItemsProduceOneRow() {
        let skill = MentionItem(group: .skills, title: "plan", detail: "Plans work")
        XCTAssertEqual(MentionMatcher.rows(for: "pl", in: [skill, skill]).count, 1)
    }

    func testTypingInsideATokenKeepsItAndRewritingItStartsANewOne() throws {
        let at = try XCTUnwrap(MentionTrigger.parse("see @re"))
        XCTAssertTrue(try XCTUnwrap(MentionTrigger.parse("see @rea")).isSameToken(as: at))
        XCTAssertTrue(try XCTUnwrap(MentionTrigger.parse("see @r")).isSameToken(as: at))
        XCTAssertFalse(try XCTUnwrap(MentionTrigger.parse("see @bar")).isSameToken(as: at))
        XCTAssertFalse(try XCTUnwrap(MentionTrigger.parse("look @re")).isSameToken(as: at))
    }

    private func content(_ name: String, snippet: String = "a passage") -> MentionItem {
        MentionItem(group: .files, title: name, detail: "/x/\(name)", snippet: snippet, viaContent: true)
    }

    func testAFileFoundOnlyByItsContentIsShownWithItsSnippet() {
        let rows = MentionMatcher.rows(for: "turbine", in: [content("Q3 report.pdf", snippet: "the turbine blades wore")])
        XCTAssertEqual(rows.map(\.item.title), ["Q3 report.pdf"])
        XCTAssertEqual(rows.first?.item.snippet, "the turbine blades wore")
        XCTAssertEqual(rows.first?.rank, MentionMatcher.contentRank)
        XCTAssertEqual(rows.first?.match.isEmpty, true)
    }

    func testAFileWithoutContentOrNameMatchStaysOut() {
        XCTAssertTrue(MentionMatcher.rows(for: "turbine", in: [item(.files, "notes.txt")]).isEmpty)
    }

    func testContentHitsFollowNameHitsKeepTheIndexOrderAndNeverCrowdNamesOut() {
        let byContent = ["zeta.pdf", "alpha.pdf", "mid.pdf", "beta.pdf", "omega.pdf"].map { content($0) }
        let names = (1...8).map { item(.files, "turbine \($0).txt") }
        let rows = MentionMatcher.rows(for: "turbine", in: byContent + names)
        XCTAssertEqual(rows.count, MentionMatcher.perGroup)
        XCTAssertEqual(rows.map(\.item.title), names.map(\.title), "eight names fill the group, so no content row is left")
        let some = MentionMatcher.rows(for: "turbine", in: byContent + names.prefix(2))
        XCTAssertEqual(some.map(\.item.title), ["turbine 1.txt", "turbine 2.txt", "zeta.pdf", "alpha.pdf", "mid.pdf"], "name hits first, then at most three content hits in index order")
    }

    func testAContentHitWhoseNameAlsoMatchesRanksAsAName() {
        let both = MentionItem(group: .files, title: "turbine.pdf", detail: "/x/turbine.pdf", snippet: "s", viaContent: true)
        let rows = MentionMatcher.rows(for: "turb", in: [content("zeta.pdf"), both])
        XCTAssertEqual(rows.map(\.item.title), ["turbine.pdf", "zeta.pdf"])
        XCTAssertEqual(rows.map(\.rank), [0, MentionMatcher.contentRank])
    }

    func testAnIndexHitCarriesItsSnippetAndHowItWasFound() {
        let found = FileHit(path: "/Users/me/Q3.pdf", name: "Q3.pdf", isDirectory: false, size: 1, modified: .now, score: 1, snippet: "turbine blades", via: .content)
        let named = FileHit(path: "/Users/me/turbine.txt", name: "turbine.txt", isDirectory: false, size: 1, modified: .now, score: 1)
        let items = [found, named].map(MentionItem.init)
        XCTAssertEqual(items.map(\.group), [.files, .files])
        XCTAssertEqual(items[0].title, "Q3.pdf")
        XCTAssertEqual(items[0].detail, "/Users/me/Q3.pdf")
        XCTAssertEqual(items[0].snippet, "turbine blades")
        XCTAssertTrue(items[0].viaContent)
        XCTAssertNil(items[1].snippet)
        XCTAssertFalse(items[1].viaContent)
    }

    func testSpotlightAnswersTheMentionList() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appendingPathComponent("budget.xlsx")
        try Data("x".utf8).write(to: sheet)
        let asked = Mutex<[String]>([])
        let search = SpotlightSearch(home: folder.path, source: { predicate, _, _, _ in
            asked.withLock { $0.append(predicate) }
            return predicate.hasPrefix("kMDItemFSName") ? [.init(path: sheet.path, name: "budget.xlsx")] : []
        })
        let hits = await FileSearch.findHits("budget", limit: 5, search: search)
        XCTAssertTrue(asked.withLock { $0 }.contains(#"kMDItemFSName == "*budget*"cd"#))
        XCTAssertEqual(hits.map(\.path), [sheet.path])
        XCTAssertEqual(hits.map(\.name), ["budget.xlsx"])
        XCTAssertEqual(hits.map(\.via), [.name])
        XCTAssertNil(hits.first?.snippet)
    }

    func testASpotlightHitBecomesAChipTheComposerCanAttach() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let note = folder.appendingPathComponent("Budget notes.txt")
        try Data("Q3 budget: turbine overhaul".utf8).write(to: note)
        let search = SpotlightSearch(home: folder.path, source: { predicate, _, _, _ in
            predicate.hasPrefix("kMDItemFSName") ? [.init(path: note.path, name: "Budget notes.txt", size: 27, modified: .now)] : []
        })
        let hits = await FileSearch.findHits("budget", search: search)
        let hit = try XCTUnwrap(hits.first)
        let item = MentionItem(hit)
        XCTAssertEqual(item.group, .files)
        XCTAssertEqual(item.title, "Budget notes.txt")
        XCTAssertEqual(item.detail, note.path)
        XCTAssertFalse(item.viaContent)
        // The composer reads the file from the row's path alone.
        let attachment = await AttachmentLoader.loadOffMain(url: URL(fileURLWithPath: item.detail))
        XCTAssertEqual(attachment?.filename, "Budget notes.txt")
        XCTAssertEqual(attachment?.text?.contains("turbine overhaul"), true)
    }
}
