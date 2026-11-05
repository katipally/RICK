@testable import Rick
import XCTest

final class WordPacerTests: XCTestCase {
    private let tick = 1.0 / 60

    private func words(_ count: Int, from start: Int = 0) -> String {
        (start..<start + count).map { "w\($0) " }.joined()
    }

    private func run(_ pacer: inout WordPacer, seconds: Double) -> [Int] {
        (0..<Int((seconds / tick).rounded())).map { _ in
            let before = pacer.backlog
            pacer.advance(by: tick)
            return before - pacer.backlog
        }
    }

    private func pacer(_ text: String, final: Bool = false) -> WordPacer {
        var pacer = WordPacer()
        pacer.update(text, final: final)
        return pacer
    }

    private func boundaries(of text: String) -> Set<Int> {
        Set(text.indices.map { text.utf8.distance(from: text.startIndex, to: $0) } + [text.utf8.count])
    }

    func testEmptyTextHasNothingToRelease() {
        var pacer = pacer("")
        XCTAssertTrue(pacer.isDrained)
        XCTAssertFalse(pacer.advance(by: 1))
        XCTAssertEqual(pacer.shown, 0)
        pacer.update("", final: true)
        XCTAssertEqual(pacer.shown, 0)
    }

    func testBurstIsReleasedAtTheBaseRate() {
        var pacer = pacer(words(20))
        let released = run(&pacer, seconds: 0.5)
        XCTAssertLessThanOrEqual(released.max() ?? 0, 1)
        XCTAssertEqual(20 - pacer.backlog, Int(WordPacer.wordsPerSecond * 0.5), accuracy: 2)
    }

    func testTrickleShowsEachWordAtOnce() {
        var pacer = WordPacer()
        var text = ""
        for index in 0..<10 {
            text += "w\(index) "
            pacer.update(text, final: false)
            pacer.advance(by: 0.1)
            XCTAssertEqual(pacer.shown, text.utf8.count)
        }
    }

    func testSpokenPaceHoldsTheRateWithoutCatchUpOrFlush() {
        var pacer = pacer(words(200), final: true)
        for _ in 0..<Int(2 / tick) { pacer.advance(by: tick, pace: 3) }
        XCTAssertEqual(200 - pacer.backlog, 6, accuracy: 1)
        pacer.advance(by: 0.3)
        XCTAssertGreaterThan(200 - pacer.backlog, 20, "once speech ends the flush window applies")
    }

    func testWordCountMatchesTheUnitsReleased() {
        XCTAssertEqual(WordPacer.wordCount("one two  three"), 3)
        XCTAssertEqual(WordPacer.wordCount("日本語 ok"), 4)
    }

    func testIdleTimeDoesNotBankWords() {
        var pacer = pacer(words(1))
        pacer.advance(by: 1)
        pacer.advance(by: 100)
        pacer.update(words(6), final: false)
        pacer.advance(by: tick)
        XCTAssertGreaterThanOrEqual(pacer.backlog, 4)
    }

    func testLongBacklogCatchesUpSmoothly() {
        var pacer = pacer(words(1000))
        let released = run(&pacer, seconds: 4)
        XCTAssertTrue(pacer.isDrained)
        XCTAssertLessThan(released.max() ?? 0, 40)
        XCTAssertGreaterThan(released.first ?? 0, 10)
        let busy = released.prefix { $0 > 0 }
        XCTAssertTrue(zip(busy, busy.dropFirst()).allSatisfy { $1 <= $0 + 1 }, "the rate only falls as the backlog drains")
    }

    func testRateGrowsWithBacklog() {
        var small = pacer(words(60)), large = pacer(words(600))
        _ = run(&small, seconds: 0.5)
        _ = run(&large, seconds: 0.5)
        XCTAssertGreaterThan(600 - large.backlog, 4 * (60 - small.backlog))
    }

    func testStreamEndFlushesWithinTheWindow() {
        let text = words(200) + "last"
        var pacer = pacer(text)
        pacer.advance(by: tick)
        pacer.update(text + "  \n", final: true)
        _ = run(&pacer, seconds: WordPacer.flushWindow + 2 * tick)
        XCTAssertTrue(pacer.isDrained)
        XCTAssertEqual(pacer.shown, (text + "  \n").utf8.count)
    }

    func testPartialWordWaitsForItsEnd() {
        var pacer = pacer("hello wor")
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 6)
        pacer.update("hello world", final: false)
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 6)
        pacer.update("hello world ", final: false)
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 12)
    }

    func testWhitespaceRunsTravelWithTheWordBeforeThem() {
        let text = "  a \n\n\t b  c"
        var pacer = pacer(text)
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 11)
        pacer.update(text + "  ", final: true)
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, text.utf8.count + 2)
    }

    func testBoldSpanIsReleasedWhole() {
        let text = "say **Liquid Glass** now "
        var pacer = pacer("say **Liquid ")
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 4)
        pacer.update(text, final: false)
        var seen: Set<Int> = []
        for _ in 0..<60 {
            pacer.advance(by: tick)
            seen.insert(pacer.shown)
        }
        XCTAssertEqual(seen, [4, 21, 25])
    }

    func testCodeAndLinkSpansAreReleasedWhole() {
        let code = "use `a b c` ok "
        var pacer = pacer(code)
        var seen: Set<Int> = []
        for _ in 0..<60 { pacer.advance(by: tick); seen.insert(pacer.shown) }
        XCTAssertEqual(seen, [4, 12, 15])
        let link = "see [the docs](https://x.y/z) ok "
        pacer = self.pacer(link)
        seen = []
        for _ in 0..<60 { pacer.advance(by: tick); seen.insert(pacer.shown) }
        XCTAssertEqual(seen, [4, 30, 33])
    }

    func testBracketedNumberIsAnOrdinaryWord() {
        var pacer = pacer("claim [1] and more ")
        let released = run(&pacer, seconds: 0.2)
        XCTAssertGreaterThan(released.filter { $0 > 0 }.count, 1)
    }

    func testStrayMarkerDoesNotStallPastTheLine() {
        var pacer = pacer("fn **kwargs\nnext ")
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 17)
    }

    func testUnclosedSpanGivesUpAfterMaxSpan() {
        var pacer = pacer("**" + words(WordPacer.maxSpan + 3))
        pacer.advance(by: 1)
        XCTAssertGreaterThan(pacer.shown, 0)
    }

    func testNeverSplitsAGrapheme() {
        let text = "héllo e\u{301}x 👨‍👩‍👧‍👦 🇯🇵🇺🇸 👍🏽👍🏽 a\r\nb 日本語, wörld "
        let allowed = boundaries(of: text)
        var pacer = pacer(text)
        for _ in 0..<120 {
            pacer.advance(by: tick)
            XCTAssertTrue(allowed.contains(pacer.shown), "split at \(pacer.shown)")
        }
        XCTAssertEqual(pacer.shown, text.utf8.count)
    }

    func testTextWithoutSpacesIsPacedPerCharacter() {
        var pacer = pacer("你好世界。再见")
        pacer.advance(by: tick)
        XCTAssertEqual(pacer.shown, "你".utf8.count)
        _ = run(&pacer, seconds: 1)
        XCTAssertEqual(pacer.shown, "你好世界。再见".utf8.count)
    }

    func testRewrittenTextKeepsWhatIsShown() {
        var pacer = pacer("alpha beta gamma ")
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 17)
        pacer.update("alpha BETA gamma delta ", final: false)
        XCTAssertEqual(pacer.shown, 17)
        pacer.advance(by: 1)
        XCTAssertEqual(pacer.shown, 23)
    }

    func testVeryLongReplyStaysIncremental() {
        var pacer = WordPacer()
        var text = ""
        for chunk in 0..<1000 {
            text += words(100, from: chunk * 100)
            pacer.update(text, final: false)
            pacer.advance(by: 0.05)
        }
        pacer.update(text, final: true)
        _ = run(&pacer, seconds: 60)
        XCTAssertTrue(pacer.isDrained)
        XCTAssertEqual(pacer.shown, text.utf8.count)
    }
}

@MainActor
final class StreamFlowTests: XCTestCase {
    private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testFinishedReplyShowsAtOnceAndNeverAnimates() {
        let flow = StreamFlow(text: "done **now**", streaming: false)
        XCTAssertEqual(flow.pieces.map(\.text), ["done **now**"])
        flow.update("done **now**", streaming: false)
        XCTAssertFalse(flow.animated)
    }

    func testStreamStartsEmptyThenPacesToTheFullText() async {
        let text = (0..<60).map { "w\($0) " }.joined()
        let flow = StreamFlow(text: "", streaming: true)
        XCTAssertTrue(flow.pieces.isEmpty)
        flow.update(text, streaming: true)
        await eventually { !flow.pieces.isEmpty }
        XCTAssertLessThan(flow.pieces.map(\.text).joined().utf8.count, text.utf8.count)
        flow.update(text, streaming: false)
        await eventually { flow.pieces.map(\.text) == [text] }
        XCTAssertEqual(flow.pieces.map(\.text), [text])
    }

    func testStoppedStreamFlushesWithoutLosingText() async {
        let text = (0..<400).map { "w\($0) " }.joined() + "tail"
        let flow = StreamFlow(text: "", streaming: true)
        flow.update(text, streaming: true)
        flow.update(text, streaming: false)
        await eventually { flow.pieces.map(\.text) == [text] }
        XCTAssertEqual(flow.pieces.map(\.text), [text])
    }
}
