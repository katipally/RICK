@testable import Rick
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

    func testSearchDropsDependencyAndBuildFolders() {
        let home = "/Users/me"
        XCTAssertTrue(FileSearch.isUserPath("/Users/me/Documents/readme.md", home: home))
        XCTAssertFalse(FileSearch.isUserPath("/Users/me/app/node_modules/pkg/readme.md", home: home))
        XCTAssertFalse(FileSearch.isUserPath("/Users/me/app/build/readme.md", home: home))
        XCTAssertFalse(FileSearch.isUserPath("/Users/me/.cache/readme.md", home: home))
        XCTAssertFalse(FileSearch.isUserPath("/Users/me/Library/readme.md", home: home))
    }

    func testSearchRanksBeforeItCapsSoTheBestMatchSurvives() {
        let deep = (1...20).map { "/Users/me/p\($0)/a/b/c/my-readme-\($0).txt" }
        let paths = deep + ["/Users/me/Docs/notes/README.md", "/Users/me/readme.txt"]
        XCTAssertEqual(FileSearch.best(paths, for: "readme", limit: 2), ["/Users/me/readme.txt", "/Users/me/Docs/notes/README.md"])
    }
}
