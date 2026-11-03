import Testing
@testable import RChat

struct EndpointerTests {
    private let t0 = ContinuousClock.now

    @Test func aTranscriptThatStaysUnchangedForTheQuietTimeEndsTheTurn() {
        var endpointer = Endpointer(quiet: .milliseconds(850))
        endpointer.feed("", at: t0)
        #expect(endpointer.verdict(at: t0 + .seconds(1)) == .listening)
        endpointer.feed("open", at: t0 + .seconds(2))
        endpointer.feed("open mail", at: t0 + .milliseconds(2500))
        #expect(endpointer.verdict(at: t0 + .milliseconds(3300)) == .listening, "800 ms since the last change")
        endpointer.feed("open mail", at: t0 + .milliseconds(3300))
        #expect(endpointer.verdict(at: t0 + .milliseconds(3350)) == .endOfTurn)
    }

    @Test func repeatingTheSameWordsOrWhitespaceDoesNotRestartTheQuietTimer() {
        var endpointer = Endpointer(quiet: .milliseconds(500))
        endpointer.feed("", at: t0)
        endpointer.feed("hello", at: t0 + .seconds(1))
        endpointer.feed("hello ", at: t0 + .milliseconds(1400))
        #expect(endpointer.verdict(at: t0 + .milliseconds(1500)) == .endOfTurn)
    }

    @Test func silenceFromTheStartIsNoSpeechAfterItsWindow() {
        var endpointer = Endpointer(noSpeech: .seconds(6))
        endpointer.feed("", at: t0)
        #expect(endpointer.verdict(at: t0 + .seconds(5)) == .listening)
        #expect(endpointer.verdict(at: t0 + .seconds(6)) == .noSpeech)
        endpointer.feed("   ", at: t0 + .seconds(7))
        #expect(endpointer.verdict(at: t0 + .seconds(8)) == .noSpeech, "blank text is still no speech")
    }

    @Test func aTurnThatNeverGoesQuietIsCutAtTheLimit() {
        var endpointer = Endpointer(quiet: .seconds(1), maxTurn: .seconds(60))
        endpointer.feed("", at: t0)
        for second in stride(from: 1, through: 70, by: 1) {
            endpointer.feed("word \(second)", at: t0 + .seconds(second))
            #expect(endpointer.verdict(at: t0 + .seconds(second)) == (second >= 60 ? .tooLong : .listening), "\(second)")
        }
    }

    @Test func theClockStartsAtTheFirstFeedAndNothingEndsBeforeIt() {
        let endpointer = Endpointer()
        #expect(endpointer.verdict(at: t0 + .seconds(100)) == .listening)
    }
}
