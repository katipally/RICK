import Foundation
import Testing
@testable import RCore

struct UtteranceEndpointTests {
    private let start = ContinuousClock.Instant.now

    @Test func nothingHeardNeverCompletes() {
        var endpoint = UtteranceEndpoint()
        endpoint.hear("  ", at: start)
        #expect(!endpoint.isComplete(at: start + .seconds(60)))
    }

    @Test func quietAfterWordsCompletesFasterAfterASentence() {
        var open = UtteranceEndpoint(), closed = UtteranceEndpoint()
        open.hear("open my calendar and", at: start)
        closed.hear("What is on my calendar?", at: start)
        let probe = start + UtteranceEndpoint.sentenceSilence + .milliseconds(10)
        #expect(!open.isComplete(at: probe))
        #expect(closed.isComplete(at: probe))
        #expect(open.isComplete(at: start + UtteranceEndpoint.silence + .milliseconds(10)))
    }

    @Test func newWordsAndLoudSoundRestartTheQuiet() {
        var endpoint = UtteranceEndpoint()
        endpoint.hear("one two", at: start)
        endpoint.hear("one two three", at: start + .seconds(1))
        #expect(!endpoint.isComplete(at: start + .seconds(2)))
        endpoint.hear(level: 0.9, at: start + .seconds(2))
        #expect(!endpoint.isComplete(at: start + .seconds(3)))
        #expect(endpoint.isComplete(at: start + .seconds(4)))
    }

    @Test func aRequestIsCutAtTheLongestEvenWhileLoud() {
        var endpoint = UtteranceEndpoint()
        endpoint.hear("talking", at: start)
        endpoint.hear(level: 1, at: start + UtteranceEndpoint.longest)
        #expect(endpoint.isComplete(at: start + UtteranceEndpoint.longest))
    }
}
