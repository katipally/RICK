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

    func testOversizedFirstArrivalIsNotReplayed() {
        let reveal = streamed([(GlyphReveal.maxAnimated + 1, 0)])
        XCTAssertEqual(reveal.settled, GlyphReveal.maxAnimated + 1)
    }

    func testOversizedLaterArrivalAnimatesOnlyItsNewestGlyphs() {
        let count = 10 + GlyphReveal.maxAnimated + 100
        let reveal = streamed([(10, 0), (count, 1)])
        XCTAssertEqual(reveal.settled, count - GlyphReveal.maxAnimated)
        XCTAssertEqual(reveal.progress(of: count - GlyphReveal.maxAnimated - 1, at: 1), 1)
        XCTAssertEqual(reveal.progress(of: count - 1, at: 1), 0)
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
}
