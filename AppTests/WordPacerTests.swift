@testable import Rick
import RChat
import RCore
import RHome
import RStore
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

    func testBurstIsReleasedAboutTheBaseRate() {
        var pacer = pacer(words(20))
        let released = run(&pacer, seconds: 0.5)
        XCTAssertLessThanOrEqual(released.max() ?? 0, 1)
        XCTAssertGreaterThanOrEqual(20 - pacer.backlog, Int(WordPacer.wordsPerSecond * 0.5))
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

    func testSpokenPaceHoldsTheRateWithoutCatchUp() {
        var pacer = pacer(words(200), final: true)
        for _ in 0..<Int(2 / tick) { pacer.advance(by: tick, pace: 3) }
        XCTAssertEqual(200 - pacer.backlog, 6, accuracy: 1)
        let released = run(&pacer, seconds: 0.3)
        XCTAssertGreaterThan(200 - pacer.backlog, 20, "once speech ends the backlog drains")
        XCTAssertLessThan(released.first ?? 0, 2, "and the rate eases up from the spoken one")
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
        XCTAssertLessThan(released.max() ?? 0, 20)
        XCTAssertLessThan(released.first ?? 0, 3, "the catch-up eases in")
        let peak = released.firstIndex(of: released.max() ?? 0) ?? 0
        let falling = released[peak...].prefix { $0 > 0 }
        XCTAssertTrue(zip(falling, falling.dropFirst()).allSatisfy { $1 <= $0 + 1 }, "past its peak the rate only falls as the backlog drains")
    }

    func testRateGrowsWithBacklog() {
        var small = pacer(words(60)), large = pacer(words(600))
        _ = run(&small, seconds: 0.5)
        _ = run(&large, seconds: 0.5)
        XCTAssertGreaterThan(600 - large.backlog, 4 * (60 - small.backlog))
    }

    func testStreamEndDrainsWithoutADump() {
        let text = words(60) + "last"
        var pacer = pacer(text)
        pacer.advance(by: tick)
        pacer.update(text + "  \n", final: true)
        let released = run(&pacer, seconds: 1.5)
        XCTAssertTrue(pacer.isDrained)
        XCTAssertEqual(pacer.shown, (text + "  \n").utf8.count)
        XCTAssertLessThanOrEqual(released.max() ?? 0, 2)
        XCTAssertGreaterThan(released.filter { $0 > 0 }.count, 30, "spread over many frames")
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

    func testAdvancingUpToAWordCountReleasesOnlyWhatFitsAndNeverTakesBack() {
        var pacer = self.pacer("one two three four five ")
        XCTAssertFalse(pacer.advance(by: 1, upTo: 0.9))
        XCTAssertTrue(pacer.advance(by: 1, upTo: 2.5))
        XCTAssertEqual(pacer.wordsShown, 2)
        XCTAssertFalse(pacer.advance(by: 1, upTo: 1))
        XCTAssertEqual(pacer.wordsShown, 2)
        pacer.advance(by: 1, upTo: 99)
        XCTAssertEqual(pacer.wordsShown, 5)
    }

    func testWordsHeldBackByALimitDoNotBankCredit() {
        var pacer = self.pacer(words(40))
        pacer.advance(by: 5, upTo: 0)
        let released = (0..<20).map { _ in
            let before = pacer.wordsShown
            pacer.advance(by: tick, upTo: 99)
            return pacer.wordsShown - before
        }
        XCTAssertLessThanOrEqual(released.max() ?? 0, 2, "a voice that skips ahead lets the words out smoothly")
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

/// Speech on the harness's clock: each line plays after `latency`, at `rate` words a second, with `pause` between lines.
@MainActor private final class TimedSpeech: SpeechOutput {
    static let rate = SpeechPace.typical, latency = 0.4, pause = 0.25
    var now = 0.0
    private(set) var lines: [(text: String, words: Int, start: Double)] = []
    private var end = 0.0
    var isSpeaking: Bool { now < end }
    var level: Float { 0 }
    var wordsPerSecond: Double { Self.rate }
    var wordsSpoken: (queued: Int, heard: Double)? {
        (lines.reduce(0) { $0 + $1.words }, lines.reduce(0) { $0 + min(Double($1.words), max(0, (now - $1.start) * Self.rate)) })
    }
    func speak(_ text: String) async -> Bool { enqueue(text); return true }
    func enqueue(_ text: String) {
        let words = WordPacer.wordCount(text), start = max(now + Self.latency, end)
        lines.append((text, words, start))
        end = start + Double(words) / Self.rate + Self.pause
    }
    func drained() async -> Bool { true }
    func stop() { end = now }
}

/// Plays a multi-part agent reply through the chat's coalescing, one `StreamFlow` per text part as `FadingMarkdown` makes them, and the spoken reply,
/// on a simulated millisecond clock, and records what each part shows when.
@MainActor
final class ReplyTimelineTests: XCTestCase {
    private enum Step { case text(String), tool(seconds: Double) }

    private static let answer = """
    ## What I found

    Your screen shows **Xcode** with the `RickApp` target selected, and the last build **failed** with three errors. The errors all come from the same file, so this should be a quick fix.

    - `ChatStore.swift` calls a method that was renamed in the last commit.
    - The `Reply` type gained a new case that one `switch` does not handle yet.
    - A test target still imports a module that no longer exists after the package split.
    - There is also a warning about an unused variable in the voice pipeline.

    Here is what I suggest you do next, in order:

    1. Rename the call in `ChatStore.swift` to the new method name and rebuild.
    2. Add the missing case to the switch, and decide whether it should show a row or nothing at all.
    3. Remove the stale import from the test target, then run the tests again to make sure nothing else depends on it.

    Once those three are done the build should pass. If it still fails, send me the new log and I will take another look at it. I can also open the file for you and make the first change right away if you would like me to do that.
    """

    private static let script: [Step] = [
        .text("I'll take a look at your screen."), .tool(seconds: 1.2),
        .text("I can see your editor with a Swift file open. Let me check the build log too."), .tool(seconds: 0.8),
        .text(answer),
    ]

    private struct Arrival { let at: Double; let event: RickEvent }

    /// Model output as a provider streams it: tokens of up to four characters, in network bursts 40 to 160 ms apart.
    private static func arrivals(tokensPerSecond: Double, seed: UInt64) -> [Arrival] {
        var state = seed
        func random() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
        var out: [Arrival] = [], time = 0.8, text = "", tool = 0
        for step in script {
            switch step {
            case .tool(let seconds):
                tool += 1
                out.append(Arrival(at: time, event: .toolStarted(name: "screen_context", id: "\(tool)", argument: "")))
                time += seconds
                out.append(Arrival(at: time, event: .toolFinished(name: "screen_context", id: "\(tool)", status: .done, result: "ok", ms: Int(seconds * 1000))))
                time += 0.4
            case .text(let part):
                var tokens: [String] = [], word = ""
                for c in (text.isEmpty ? part : " " + part) {
                    if c.isWhitespace, !word.isEmpty, !word.last!.isWhitespace || word.count >= 4 { tokens.append(word); word = "" }
                    word.append(c)
                    if word.count >= 4, !c.isWhitespace { tokens.append(word); word = "" }
                }
                tokens.append(word)
                var index = 0
                while index < tokens.count {
                    let gap = 0.04 + 0.12 * random()
                    time += gap
                    let count = max(1, Int((tokensPerSecond * gap).rounded()))
                    text += tokens[index..<min(index + count, tokens.count)].joined()
                    index += count
                    out.append(Arrival(at: time, event: .textSnapshot(text: text)))
                }
            }
        }
        return out
    }

    private struct Timeline {
        /// Words each text part shows at each millisecond it changed.
        var shown: [Int: [(at: Double, words: Int)]] = [:]
        var spoken: [(text: String, start: Double)] = []
        var source: [ReplyPart] = []

        func perTick(_ width: Double = 0.05) -> [(at: Double, part: Int, words: Int)] {
            shown.flatMap { part, changes -> [(at: Double, part: Int, words: Int)] in
                var buckets: [Int: Int] = [:], last = 0
                for change in changes { buckets[Int(change.at / width), default: 0] += change.words - last; last = change.words }
                return buckets.map { (Double($0.key) * width, part, $0.value) }
            }.sorted { ($0.at, $0.part) < ($1.at, $1.part) }
        }

        var maxPerTick: Int { perTick().map(\.words).max() ?? 0 }

        /// When each part showed its first word and its last.
        func span(of part: Int) -> (first: Double, last: Double)? {
            guard let changes = shown[part], let first = changes.first(where: { $0.words > 0 }), let last = changes.last else { return nil }
            return (first.at, last.at)
        }

        /// For each line said from the reply, when it began to be heard and when its first word showed.
        var sync: [(line: String, heard: Double, shown: Double)] {
            var words: [(part: Int, index: Int, word: String)] = []
            for (part, value) in source.enumerated() {
                guard case .text(let text) = value else { continue }
                for (index, word) in text.split(whereSeparator: \.isWhitespace).enumerated() { words.append((part, index, Self.plain(word))) }
            }
            var cursor = 0
            return spoken.compactMap { line in
                let head = line.text.split(separator: " ").prefix(3).map(Self.plain)
                guard line.text != SpokenStream.tail,
                      let found = words.indices.dropFirst(cursor).first(where: { words[$0...].prefix(head.count).map(\.word) == head }),
                      let at = shown[words[found].part]?.first(where: { $0.words > words[found].index })?.at else { return nil }
                cursor = found + 1
                return (line.text, line.start, at)
            }
        }

        private static func plain(_ word: some StringProtocol) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
    }

    private func play(tokensPerSecond: Double, voice: Bool, seed: UInt64 = 7, interruptAt: Double? = nil, reopenAt: Double? = nil) throws -> Timeline {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-timeline-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        chat.messages = [.user(id: "u", content: [.text("what's on my screen")]), DisplayMessage(id: "r", role: .assistant)]
        let speech = TimedSpeech()
        var clock = 0.0, ended = false
        let origin = ContinuousClock.now
        let replies = SpokenReplies(speech: speech, enabled: { voice }, now: { origin + .milliseconds(Int(clock * 1000)) })
        if voice { replies.sentByVoice(during: 1) }
        // The real consumer lets go once the output has said everything after the run ended.
        chat.replyPace = { voice && (!ended || speech.isSpeaking) ? replies.voice : nil }

        var engine = Reply(), pending: Reply?, timer: Double?
        var flows: [Int: StreamFlow] = [:], wakes: [Int: Double] = [:], seenText: [Int: (String, Bool)] = [:]
        var timeline = Timeline()

        func record(_ part: Int, _ words: Int) {
            if timeline.shown[part]?.last?.words != words { timeline.shown[part, default: []].append((clock, words)) }
        }
        func step(_ part: Int) {
            guard let flow = flows[part] else { return }
            wakes[part] = flow.step(at: clock).map { clock + $0 }
            record(part, WordPacer.wordCount(flow.pieces.map(\.text).joined()))
        }
        /// What `HomeView` and `FadingMarkdown` do with the reply on screen: every text part of the reply the run streams gets a flow.
        func views() {
            let reply = chat.messages[1].reply
            for (index, part) in reply.parts.enumerated() {
                guard case .text(let text) = part else { continue }
                let streaming = reply.end == nil && index == reply.parts.count - 1
                guard seenText[index].map({ $0 != (text, streaming) }) ?? true else { continue }
                seenText[index] = (text, streaming)
                let flow = flows[index] ?? StreamFlow(text: text, streaming: true, shown: chat.shown(part: index, of: "r") ?? "", clocked: false)
                flows[index] = flow
                flow.update(text, streaming: streaming, at: clock, pace: { chat.pace(part: index, of: "r") }, reveal: { chat.reveal($0, part: index, of: "r") })
                step(index)
            }
        }
        func draw(_ reply: Reply) { chat.messages[1].reply = reply; views() }
        func flush() { timer = nil; if let reply = pending { pending = nil; draw(reply) } }
        func show(_ reply: Reply) {
            if reply.end != nil { flush() } else if timer != nil { pending = reply; return } else { timer = clock + 0.033 }
            draw(reply)
        }

        let arrivals = Self.arrivals(tokensPerSecond: tokensPerSecond, seed: seed)
        var next = 0
        for millisecond in 0..<60_000 {
            clock = Double(millisecond) / 1000
            speech.now = clock
            while next < arrivals.count, arrivals[next].at <= clock {
                let event = arrivals[next].event
                replies.feed(run: 1, event: event)
                if case .textSnapshot = event {} else { flush() }
                engine.apply(event)
                show(engine)
                next += 1
            }
            if next == arrivals.count, !ended, clock >= (arrivals.last?.at ?? 0) + 0.2 {
                ended = true
                engine.finish(.complete)
                replies.settled(run: 1, reply: engine.text)
                show(engine)
            }
            if let due = timer, due <= clock { flush() }
            if let at = interruptAt, clock == at {
                chat.interrupt()
                replies.cutOff()
                speech.stop()
                views()
            }
            if let at = reopenAt, clock == at { (flows, wakes, seenText) = ([:], [:], [:]); views() }
            for (part, wake) in wakes where wake <= clock { step(part) }
            if ended, wakes.values.allSatisfy({ $0 > clock + 5 }), !speech.isSpeaking { break }
        }
        timeline.spoken = speech.lines.map { ($0.text, $0.start) }
        timeline.source = chat.messages[1].reply.parts
        return timeline
    }

    private func report(_ name: String, _ timeline: Timeline) {
        var lines = ["== \(name): max words in one 50 ms tick \(timeline.maxPerTick)"]
        for part in timeline.shown.keys.sorted() {
            if let span = timeline.span(of: part) { lines.append("part \(part): first word \(String(format: "%.2f", span.first)) s, last \(String(format: "%.2f", span.last)) s") }
        }
        lines.append(timeline.perTick().filter { $0.words != 0 }.map { "\(String(format: "%.2f", $0.at))p\($0.part):\($0.words)" }.joined(separator: " "))
        for line in timeline.sync { lines.append("heard at \(String(format: "%.2f", line.heard)), shown at \(String(format: "%.2f", line.shown)): \(line.line)") }
        print(lines.joined(separator: "\n"))
    }

    /// Every text part shows all its words, one part after the other, and never more than `bound` words in a tick.
    private func assertFlows(_ timeline: Timeline, bound: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(timeline.maxPerTick, bound, "words land in chunks", file: file, line: line)
        var previous: (part: Int, last: Double)?
        for (index, part) in timeline.source.enumerated() {
            guard case .text(let text) = part else { continue }
            XCTAssertEqual(timeline.shown[index]?.last?.words, WordPacer.wordCount(text), "part \(index) shows all its words", file: file, line: line)
            let span = timeline.span(of: index)
            if let previous, let span { XCTAssertGreaterThanOrEqual(span.first, previous.last, "part \(index) starts before part \(previous.part) is shown", file: file, line: line) }
            if let span { previous = (index, span.last) }
            let counts = timeline.shown[index]?.map(\.words) ?? []
            XCTAssertEqual(counts, counts.sorted(), "part \(index) never takes words back", file: file, line: line)
        }
    }

    func testRepliesFlowWordByWordAtAnyModelSpeed() throws {
        // Up to 80 tokens a second the words keep pace in at most 4 a tick; at 200 the text keeps up with the model rather than falling behind it.
        for (rate, bound) in [(30.0, 4), (80.0, 4), (200.0, 8)] {
            let timeline = try play(tokensPerSecond: rate, voice: false)
            report("no voice, \(Int(rate)) tok/s", timeline)
            assertFlows(timeline, bound: bound)
        }
    }

    func testSpokenReplyShowsEachSentenceAsItIsHeard() throws {
        let timeline = try play(tokensPerSecond: 60, voice: true)
        report("voice, 60 tok/s", timeline)
        assertFlows(timeline, bound: 4)
        XCTAssertFalse(timeline.sync.isEmpty)
        for line in timeline.sync {
            XCTAssertLessThan(abs(line.shown - line.heard), 1, "\(line.line) shown \(line.shown) s, heard \(line.heard) s")
        }
        let opener = try XCTUnwrap(timeline.span(of: 0))
        XCTAssertLessThan(opener.first, 2, "an opener the voice drops as chatter does not wait for it")
    }

    func testViewMadeAgainResumesWhereTheLastLeftOff() throws {
        let timeline = try play(tokensPerSecond: 60, voice: false, reopenAt: 5)
        report("reopened at 5 s", timeline)
        assertFlows(timeline, bound: 4)
    }

    func testInterruptFreezesTheReplyAtWhatIsShown() throws {
        let timeline = try play(tokensPerSecond: 60, voice: true, interruptAt: 12)
        report("voice, interrupted at 12 s", timeline)
        let after = timeline.shown.values.flatMap { $0 }.filter { $0.at > 12 }
        XCTAssertTrue(after.isEmpty, "nothing shows after the interrupt: \(after)")
        for (index, part) in timeline.source.enumerated() {
            guard case .text(let text) = part else { continue }
            XCTAssertEqual(WordPacer.wordCount(text), timeline.shown[index]?.last?.words, "part \(index) keeps only what was shown")
        }
    }
}
