@testable import Rick
import AppKit
import SwiftUI
import XCTest

@MainActor
final class SettledPrefixTests: XCTestCase {
    private let later = SettledPrefix.settleDelay + 1

    /// Feeds `text` at time 0, then lets every cut settle.
    private func settled(_ text: String) -> [SettledPrefix.Cut] {
        let prefix = SettledPrefix()
        prefix.update(text, now: 0)
        prefix.update(text, now: later)
        return prefix.cuts
    }

    private func pieces(_ text: String) -> [String] {
        let ends = settled(text).map(\.offset) + [text.utf8.count]
        return zip([0] + ends, ends).map { String(decoding: text.utf8.dropFirst($0).prefix($1 - $0), as: UTF8.self) }
    }

    private func gaps(_ text: String) -> [CGFloat] { settled(text).map(\.gap) }

    func testCutsBeforeEachBlockOnceItsFirstLineIsComplete() {
        XCTAssertEqual(pieces("First\n\nSecond\n\nThird\n"), ["First\n\n", "Second\n\n", "Third\n"])
        XCTAssertEqual(gaps("First\n\nSecond\n\nThird\n"), [10, 10])
    }

    func testNoCutUntilTheNextBlockHasAWholeFirstLine() {
        XCTAssertEqual(settled("First\n\nSecond"), [])
    }

    func testNothingSettlesBeforeTheFadeEnds() {
        let prefix = SettledPrefix()
        let text = "One\n\nTwo\n"
        prefix.update(text, now: 5)
        prefix.update(text, now: 5 + SettledPrefix.settleDelay - 0.01)
        XCTAssertEqual(prefix.cuts, [])
        XCTAssertEqual(prefix.due, 5 + SettledPrefix.settleDelay)
        prefix.promote(now: 5 + SettledPrefix.settleDelay)
        XCTAssertEqual(prefix.cuts.map(\.offset), [5])
        XCTAssertNil(prefix.due)
    }

    func testGapIsTheLargerThemeMargin() {
        XCTAssertEqual(gaps("Para\n\n## Head\n\nText\n"), [10, 3])
        XCTAssertEqual(gaps("# Big\n\nPara\n"), [4])
        XCTAssertEqual(gaps("### Small\n\nPara\n"), [2])
        XCTAssertEqual(gaps("Para\n\n```\ncode\n```\n\nText\n"), [10, 6])
    }

    func testHeadingFollowedByTextWithoutABlankLineCannotEndAPiece() {
        XCTAssertEqual(gaps("Para\n\n# Big\nmore\n\nNext\n"), [10])
    }

    func testBlankLinesInsideAFenceNeverCut() {
        XCTAssertEqual(pieces("Para\n\n```\ncode\n\nmore\n```\n\nAfter\n"), ["Para\n\n", "```\ncode\n\nmore\n```\n\n", "After\n"])
        XCTAssertEqual(pieces("Para\n\n```\ncode\n\nmore\n"), ["Para\n\n", "```\ncode\n\nmore\n"])
    }

    func testListsQuotesTablesAndImagesStayInOnePiece() {
        for block in ["- a\n- b", "1. a", "> quote", "| a | b |\n|---|---|", "![alt](u)", "    indented", "---", "<div>", "[x]: y"] {
            XCTAssertEqual(pieces("Para\n\n\(block)\n\nAfter\n"), ["Para\n\n\(block)\n\nAfter\n"], block)
        }
    }

    func testAListInsideTheFrontDoesNotBlockLaterCuts() {
        XCTAssertEqual(pieces("One\n\n- a\n- b\n\nTwo\n\nThree\n"), ["One\n\n- a\n- b\n\nTwo\n\n", "Three\n"])
    }

    func testEmphasisAndCodeSpansStartParagraphs() {
        XCTAssertEqual(pieces("**Bold** start\n\n`code` start\n\n*em* start\n").count, 3)
    }

    func testParagraphWithBlockSyntaxInsideDoesNotEndAPiece() {
        XCTAssertEqual(pieces("One\n\nTwo\n- item\n\nThree\n"), ["One\n\n", "Two\n- item\n\nThree\n"])
    }

    func testGrowingTextEndsWithTheSameCutsAsTheWholeText() {
        let prefix = SettledPrefix()
        let full = "One\n\nTwo\n\n```\na\n\nb\n```\n\n## Three\n\nFour\n"
        for end in full.indices { prefix.update(String(full[...end]), now: 0) }
        prefix.update(full, now: later)
        XCTAssertEqual(prefix.cuts, settled(full))
    }

    func testRewrittenTextStartsOver() {
        let prefix = SettledPrefix()
        prefix.update("One\n\nTwo\n\nThree\n", now: 0)
        prefix.update("One\n\nTwo\n\nThree\n", now: later)
        XCTAssertFalse(prefix.cuts.isEmpty)
        prefix.update("Other\n", now: later)
        XCTAssertEqual(prefix.cuts, [])
        XCTAssertNil(prefix.due)
    }

    func testWindowsLineEndingsCount() {
        XCTAssertEqual(pieces("One\r\n\r\nTwo\r\n\r\nThree\r\n"), ["One\r\n\r\n", "Two\r\n\r\n", "Three\r\n"])
    }

    /// Hosted in a window and given a few turns, because Markdown block margins resolve through preferences after the first layout.
    private func height<V: View>(_ view: V) async throws -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: 412, alignment: .leading).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 600, height: 4000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }
        return host.fittingSize.height
    }

    /// The pieces stacked with their gaps must be exactly as tall as the whole text, so cutting never moves anything.
    func testPiecesStackAsTallAsTheWholeText() async throws {
        let docs = [
            "Intro paragraph that is long enough to wrap onto a second line when it is rendered in a narrow column of text.\n\nSecond one.\n\nThird one.\n",
            "Para\n\n# One\n\nPara\n\n## Two\n\nPara\n\n### Three\n\nPara\n\nLast\n",
            "Para\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\nAfter code\n\n```\nsecond\n```\n\nEnd\n",
            "**Bold** lead\n\n- one\n- two\n\nPlain after list\n\n1. a\n2. b\n\nAnother\n\n> quote\n\nTail text\n\nEnd\n",
            "## Head\n\n`code` start of a paragraph\n\nLink [x](https://example.com) inside\n\n---\n\nAfter rule\n\nEnd\n",
        ]
        for doc in docs {
            let cuts = settled(doc)
            XCTAssertFalse(cuts.isEmpty, doc)
            let ends = cuts.map(\.offset) + [doc.utf8.count]
            let parts = zip([0] + ends, ends).map { String(decoding: doc.utf8.dropFirst($0).prefix($1 - $0), as: UTF8.self) }
            let stacked = VStack(alignment: .leading, spacing: 0) {
                ForEach(parts.indices, id: \.self) { index in
                    ReplyMarkdown(text: parts[index]).padding(.top, index == 0 ? 0 : cuts[index - 1].gap)
                }
            }
            let (split, whole) = try await (height(stacked), height(ReplyMarkdown(text: doc)))
            XCTAssertEqual(split, whole, accuracy: 0.5, doc)
        }
    }
}
