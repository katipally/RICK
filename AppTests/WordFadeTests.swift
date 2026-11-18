@testable import Rick
import XCTest

final class WordFadeTests: XCTestCase {
    private let fade = RickMotion.wordFadeDuration

    private func streamed(_ arrivals: [(count: Int, at: Double)]) -> GlyphReveal {
        var reveal = GlyphReveal()
        for arrival in arrivals { reveal.grow(to: arrival.count, at: arrival.at) }
        return reveal
    }

    func testFirstWordsOfAStreamFadeIn() {
        let reveal = streamed([(12, 0)])
        XCTAssertEqual(reveal.settled, 0)
        XCTAssertEqual(reveal.progress(of: 5, at: 0), 0)
        XCTAssertEqual(reveal.progress(of: 5, at: 1), 1)
    }

    func testNewGlyphsFadeFromZeroToOne() {
        let reveal = streamed([(10, 0), (16, 1)])
        XCTAssertEqual(reveal.progress(of: 12, at: 1), 0)
        let middle = reveal.progress(of: 12, at: 1 + fade / 2)
        XCTAssertGreaterThan(middle, 0)
        XCTAssertLessThan(middle, 1)
    }

    func testGlyphsAlreadyShownNeverAnimateAgain() {
        let reveal = streamed([(10, 0), (16, 1), (30, 1.1)])
        XCTAssertEqual(reveal.progress(of: 3, at: 1.1), 1)
        let before = streamed([(10, 0), (16, 1)]).progress(of: 12, at: 1.1)
        XCTAssertEqual(reveal.progress(of: 12, at: 1.1), before)
    }

    func testGlyphsOfOneArrivalStartInOrder() {
        let reveal = streamed([(10, 0), (20, 1)])
        let time = 1 + fade / 2
        XCTAssertGreaterThan(reveal.progress(of: 10, at: time), reveal.progress(of: 19, at: time))
    }

    func testStaggerOfABigArrivalIsCapped() {
        let reveal = streamed([(10, 0), (210, 1)])
        let lastStarts = 1 + GlyphReveal.maxStagger
        XCTAssertGreaterThan(reveal.progress(of: 209, at: lastStarts + 0.01), 0)
        XCTAssertEqual(reveal.progress(of: 209, at: lastStarts - 0.01), 0)
    }

    func testFinishedArrivalsSettleOnTheNextGrowth() {
        let reveal = streamed([(10, 0), (16, 1), (22, 5)])
        XCTAssertEqual(reveal.settled, 16)
        XCTAssertEqual(reveal.chunks.count, 1)
    }

    private func swept(lines: ClosedRange<Int>) -> GlyphReveal {
        var reveal = GlyphReveal()
        reveal.grow(to: GlyphReveal.maxAnimated + 1, at: 0) { _ in lines }
        return reveal
    }

    func testOversizedFirstArrivalSweepsDownByLine() {
        let reveal = swept(lines: 0...10)
        XCTAssertEqual(reveal.look(of: 0, line: 0, at: 0).progress, 0)
        let top = reveal.look(of: 0, line: 0, at: 0.2), lower = reveal.look(of: 0, line: 5, at: 0.2)
        XCTAssertGreaterThan(top.progress, lower.progress)
        XCTAssertTrue(top.sharp)
        XCTAssertEqual(reveal.look(of: 0, line: 10, at: 0.6).progress, 1)
    }

    func testSweepNeverOutlastsItsCap() {
        let reveal = swept(lines: 0...200)
        XCTAssertLessThanOrEqual(reveal.chunks[0].finish, GlyphReveal.maxSweep + 1e-9)
        XCTAssertEqual(reveal.look(of: 0, line: 500, at: GlyphReveal.maxSweep).progress, 1)
    }

    func testLinesAboveTheSweptOnesComeInWithTheFirst() {
        let reveal = swept(lines: 20...30)
        XCTAssertEqual(reveal.look(of: 0, line: 0, at: 0.1), reveal.look(of: 0, line: 20, at: 0.1))
    }

    func testOneLineSweepIsAPlainFade() {
        let reveal = swept(lines: 4...4)
        XCTAssertEqual(reveal.look(of: 0, line: 0, at: 0.05), reveal.look(of: 0, line: 9, at: 0.05))
        XCTAssertEqual(reveal.look(of: 0, line: 0, at: 0.2).progress, 1)
    }

    func testOversizedLaterArrivalSweepsOnlyTheNewGlyphs() {
        let count = 10 + GlyphReveal.maxAnimated + 100
        var reveal = streamed([(10, 0)])
        reveal.grow(to: count, at: 1) { _ in 3...8 }
        XCTAssertEqual(reveal.settled, 10)
        XCTAssertEqual(reveal.look(of: count - 1, line: 3, at: 1).progress, 0)
        XCTAssertNotNil(reveal.chunks.last?.sweep)
    }

    func testWordsBlurWhileSweptLinesOnlyFade() {
        XCTAssertFalse(streamed([(10, 0)]).look(of: 5, line: 0, at: fade / 2).sharp)
    }

    func testShrinkingTextDropsTheGlyphsThatWentAway() {
        var reveal = streamed([(10, 0), (30, 1)])
        reveal.grow(to: 15, at: 1.05)
        XCTAssertEqual(reveal.total, 15)
        XCTAssertEqual(reveal.progress(of: 20, at: 5), 0)
        XCTAssertEqual(reveal.progress(of: 14, at: 5), 1)
    }

    func testGlyphNotCountedYetStaysHidden() {
        let reveal = streamed([(10, 0), (16, 1)])
        XCTAssertEqual(reveal.progress(of: 16, at: 9), 0)
    }

    func testReplyPastTheLimitStopsFading() {
        let reveal = streamed([(10, 0), (GlyphReveal.maxFaded - 5, 1), (GlyphReveal.maxFaded + 20, 1.05)])
        XCTAssertEqual(reveal.settled, GlyphReveal.maxFaded + 20)
        XCTAssertEqual(reveal.progress(of: GlyphReveal.maxFaded + 19, at: 1.05), 1)
    }

    func testWordsReleasedOffscreenAreShownWhenTheReplyReturns() {
        let box = RevealBox()
        box.state.withLock { $0.visible = 1...1 }
        XCTAssertTrue(box.state.withLock { $0.offscreen })
        box.state.withLock { state in
            for (count, time) in [(12, 0.0), (30, 0.1), (60, 0.2)] {
                state.reveal.grow(to: count, at: state.offscreen ? -.infinity : time)
            }
            state.visible = 0.5...1
        }
        let (reveal, offscreen) = box.state.withLock { ($0.reveal, $0.offscreen) }
        XCTAssertFalse(offscreen)
        for glyph in 0..<60 { XCTAssertEqual(reveal.progress(of: glyph, at: 0.2), 1) }
    }

    func testWordsArrivingInViewStillFade() {
        let box = RevealBox()
        box.state.withLock { $0.visible = 0...1 }
        box.state.withLock { $0.reveal.grow(to: 12, at: $0.offscreen ? -.infinity : 0) }
        XCTAssertEqual(box.state.withLock { $0.reveal }.progress(of: 5, at: 0), 0)
    }
}

private extension GlyphReveal {
    func progress(of glyph: Int, at time: Double) -> Double { look(of: glyph, line: 0, at: time).progress }
}
