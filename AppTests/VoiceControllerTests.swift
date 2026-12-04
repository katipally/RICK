@testable import Rick
import AVFoundation
import Foundation
import RChat
import RHome
import RStore
import XCTest

final class FakeEngine: TranscriberEngine, @unchecked Sendable {
    private let lock = NSLock()
    private let output: AsyncStream<TranscriptEvent>.Continuation
    private let events: AsyncStream<TranscriptEvent>
    private var counts = (stops: 0, starts: 0, aheads: 0, discards: 0)
    var heard: String

    init(heard: String = "") {
        self.heard = heard
        (events, output) = AsyncStream<TranscriptEvent>.makeStream()
    }

    var stops: Int { lock.withLock { counts.stops } }
    var starts: Int { lock.withLock { counts.starts } }
    var aheads: Int { lock.withLock { counts.aheads } }
    var discards: Int { lock.withLock { counts.discards } }
    func emit(_ event: TranscriptEvent) { output.yield(event) }
    func end() { output.finish() }
    func start(locale: Locale) -> AsyncStream<TranscriptEvent> { lock.withLock { counts.starts += 1 }; return events }
    func listenAhead() { lock.withLock { counts.aheads += 1 } }
    func discard() async {
        lock.withLock { counts.discards += 1 }
        _ = await stop()
    }
    func stop() async -> String {
        lock.withLock { counts.stops += 1 }
        output.finish()
        return heard
    }
}

/// An engine whose `stop` never returns, like the speech analyzer finishing before any audio reached it.
final class HangingEngine: TranscriberEngine, @unchecked Sendable {
    private let lock = NSLock()
    private let output: AsyncStream<TranscriptEvent>.Continuation
    private let events: AsyncStream<TranscriptEvent>
    private var stopCount = 0

    init() { (events, output) = AsyncStream<TranscriptEvent>.makeStream() }

    var stops: Int { lock.withLock { stopCount } }
    func emit(_ event: TranscriptEvent) { output.yield(event) }
    func start(locale: Locale) -> AsyncStream<TranscriptEvent> { events }
    func stop() async -> String {
        lock.withLock { stopCount += 1 }
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return ""
    }
}

@MainActor
func eventually(_ message: String = "", timeout: Duration = .seconds(2), _ condition: () -> Bool,
                file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(condition(), message, file: file, line: line)
}

@MainActor
final class VoiceControllerTests: XCTestCase {
    private var engines: [FakeEngine] = []
    private var sent: [String] = []

    private func makeVoice(heard: String = "", accepts: Bool = true) -> (VoiceController, FakeEngine) {
        let engine = FakeEngine(heard: heard)
        let voice = VoiceController(makeEngine: { [unowned self] in engines.append(engine); return engine },
                                    send: { [unowned self] in sent.append($0); return accepts }, noticeDuration: .milliseconds(40))
        return (voice, engine)
    }

    private func listening(_ voice: VoiceController, _ engine: FakeEngine) async {
        voice.begin()
        XCTAssertEqual(voice.phase, .preparing)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
    }

    private func interruptible() -> (VoiceController, FakeEngine, () -> Int) {
        let engine = FakeEngine()
        var count = 0
        let voice = VoiceController(makeEngine: { engine }, send: { _ in true }, interrupt: { count += 1 }, noticeDuration: .milliseconds(40))
        return (voice, engine, { count })
    }

    func testHeardWordsGetTheDictionarySpellings() async {
        let engine = FakeEngine(heard: "ask kubernetis")
        let voice = VoiceController(makeEngine: { engine }, dictionary: { ["Kubernetes"] }, send: { [unowned self] in sent.append($0); return true }, noticeDuration: .milliseconds(40))
        await listening(voice, engine)
        voice.finish()
        await eventually { !self.sent.isEmpty }
        XCTAssertEqual(sent, ["ask Kubernetes"])
    }

    func testTheRealEngineTakesTheDictionary() {
        XCTAssertEqual(SpeechAnalyzerEngine(audio: VoiceAudioEngine(), vocabulary: ["Priya"]).vocabulary, ["Priya"])
    }

    func testAKeyOrClickInterruptsTheReplyAtOnce() {
        let (voice, _, interrupts) = interruptible()
        voice.begin()
        XCTAssertEqual(interrupts(), 1)
    }

    func testASessionDoesNotEndOnItsOwnBeforeItsLimits() async {
        let (voice, engine) = makeVoice(heard: "hi")
        await listening(voice, engine)
        engine.emit(.partial("hi"))
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertTrue(sent.isEmpty)
        voice.cancel()
    }

    private func limited(heard: String, listen: Duration = .seconds(30), silence: Duration = .seconds(30)) -> (VoiceController, FakeEngine) {
        let engine = FakeEngine(heard: heard)
        let voice = VoiceController(makeEngine: { engine }, send: { [unowned self] in sent.append($0); return true },
                                    noticeDuration: .seconds(5), listenLimit: listen, silenceLimit: silence)
        return (voice, engine)
    }

    func testTheLimitsAreTwoMinutesAndEightSecondsOfSilence() {
        XCTAssertEqual(VoiceController.maxListen, .seconds(120))
        XCTAssertEqual(VoiceController.clickSilence, .seconds(8))
    }

    func testAClickSessionSendsAfterAPauseAndSaysWhy() async {
        let (voice, engine) = limited(heard: "open mail", silence: .milliseconds(80))
        await listening(voice, engine)
        engine.emit(.partial("open mail"))
        await eventually { self.sent == ["open mail"] }
        XCTAssertEqual(voice.phase, .notice)
        XCTAssertEqual(voice.notice, "Stopped after a pause. Sent what was heard.")
        XCTAssertEqual(engine.stops, 1)
    }

    func testNewWordsKeepAClickSessionListening() async {
        let (voice, engine) = limited(heard: "a long request", silence: .milliseconds(150))
        await listening(voice, engine)
        for word in ["a", "a long", "a long request", "a long request still"] {
            engine.emit(.partial(word))
            try? await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertEqual(voice.phase, .listening, "each new word restarts the pause")
        XCTAssertTrue(sent.isEmpty)
        await eventually { self.sent == ["a long request"] }
    }

    func testAClickSessionThatHearsNothingEndsAfterThePause() async {
        let (voice, engine) = limited(heard: "", silence: .milliseconds(60))
        await listening(voice, engine)
        await eventually { voice.notice == "Didn't catch that." }
        XCTAssertTrue(sent.isEmpty)
    }

    func testTheSamePartialRepeatingInSilenceDoesNotHoldAClickSessionOpen() async {
        let (voice, engine) = limited(heard: "open mail", silence: .milliseconds(150))
        await listening(voice, engine)
        for _ in 0..<6 {
            if voice.phase == .listening { engine.emit(.partial("open mail")) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(sent, ["open mail"], "a repeat is not a new word, so the pause ran out while it kept arriving")
        XCTAssertEqual(voice.notice, "Stopped after a pause. Sent what was heard.")
    }

    func testAMicrophoneChangeMidSessionDoesNotRestartTheTimeLimit() async {
        let (voice, engine) = limited(heard: "long request", listen: .milliseconds(250))
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        try? await Task.sleep(for: .milliseconds(150))
        engine.emit(.listening)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sent, ["long request"], "the cap counts from the first audio, not from the new microphone")
    }

    func testAHoldIgnoresPausesButStopsAtTheTimeLimit() async {
        let (voice, engine) = limited(heard: "stuck key", listen: .milliseconds(250), silence: .milliseconds(40))
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(voice.phase, .listening, "a held key is still being held, so a pause does not end it")
        await eventually { self.sent == ["stuck key"] }
        XCTAssertEqual(voice.notice?.hasPrefix("Stopped after"), true)
        XCTAssertEqual(voice.notice?.hasSuffix("Sent what was heard."), true)
    }

    func testTheLimitsStartWithTheFirstAudioNotDuringTheModelDownload() async {
        let (voice, engine) = limited(heard: "late", listen: .milliseconds(60), silence: .milliseconds(40))
        voice.begin()
        engine.emit(.preparing(0.3))
        await eventually { voice.modelProgress == 0.3 }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(voice.phase, .preparing)
        XCTAssertTrue(sent.isEmpty)
        voice.cancel()
    }

    func testACancelledSessionNeverSendsWhenItsLimitWouldHaveCome() async {
        let (voice, engine) = limited(heard: "never", listen: .milliseconds(60), silence: .milliseconds(40))
        await listening(voice, engine)
        voice.cancel()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(voice.phase, .idle)
    }

    func testStopBeforeALimitSendsOnceWithNoLimitNotice() async {
        let (voice, engine) = limited(heard: "quick", listen: .milliseconds(200), silence: .milliseconds(120))
        await listening(voice, engine)
        voice.finish()
        await eventually { voice.phase == .idle }
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(sent, ["quick"])
        XCTAssertNil(voice.notice)
    }

    func testHoldStreamsTranscriptAndSendsWhatWasHeardOnFinish() async {
        let (voice, engine) = makeVoice(heard: "  open the pod bay doors ")
        await listening(voice, engine)
        engine.emit(.partial("open the"))
        await eventually { voice.transcript == "open the" }
        engine.emit(.final("open the pod "))
        engine.emit(.partial("bay"))
        await eventually { voice.transcript == "open the pod bay" }
        voice.finish()
        XCTAssertEqual(voice.phase, .finishing)
        await eventually { voice.phase == .idle }
        XCTAssertEqual(sent, ["open the pod bay doors"])
        XCTAssertEqual(engine.stops, 1)
    }

    func testBurstOfBandsPlaysOutSpacedAndClearsOnFinish() async {
        let (voice, engine) = makeVoice(heard: "hi")
        await listening(voice, engine)
        XCTAssertNil(voice.dueBands())
        let start = VoiceController.now, later = start + 10
        for value: Float in [0.2, 0.9, 0.4] { engine.emit(.bands(Bands(repeating: value))) }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(voice.dueBands(at: start))
        XCTAssertEqual(voice.dueBands(at: later), Bands(repeating: 0.9))
        XCTAssertNil(voice.dueBands(at: later))
        engine.emit(.bands(Bands(repeating: 0.5)))
        try? await Task.sleep(for: .milliseconds(50))
        voice.finish()
        XCTAssertNil(voice.dueBands(at: later))
        await eventually { voice.phase == .idle }
    }

    func testModelDownloadShowsProgressWithoutBlockingRelease() async {
        let (voice, engine) = makeVoice()
        voice.begin()
        engine.emit(.preparing(0.4))
        await eventually { voice.modelProgress == 0.4 }
        voice.finish()
        XCTAssertEqual(voice.phase, .idle)
        await eventually { engine.stops == 1 }
        XCTAssertTrue(sent.isEmpty)
    }

    func testAClickShowsGettingReadyAtOnce() async {
        let (voice, engine) = makeVoice()
        voice.begin()
        XCTAssertEqual(voice.phase, .preparing)
        XCTAssertEqual(voice.pillPhase, .preparing, "a click has no held key to answer it")
        engine.emit(.listening)
        await eventually { voice.pillPhase == .listening && voice.phase == .listening }
    }

    func testAHoldSaysGettingReadyOnlyWhileTheModelDownloads() async {
        let (voice, engine) = makeVoice()
        voice.begin(source: .hold)
        XCTAssertEqual(voice.phase, .preparing)
        XCTAssertEqual(voice.pillPhase, .idle, "no audio has arrived yet, so the pill does not claim to listen")
        engine.emit(.preparing(0.4))
        await eventually { voice.pillPhase == .preparing }
        engine.emit(.listening)
        await eventually { voice.pillPhase == .listening && voice.phase == .listening }
    }

    func testThePillStaysRestingUntilTheFirstBufferArrives() async {
        let (voice, engine) = makeVoice()
        voice.begin(source: .hold)
        engine.emit(.partial("early"))
        await eventually { voice.transcript == "early" }
        XCTAssertEqual(voice.pillPhase, .idle)
        engine.emit(.listening)
        await eventually { voice.pillPhase == .listening }
    }

    func testAHoldTakesTheEngineThatWasListeningAheadAndKeepsIt() async {
        let (voice, engine) = makeVoice(heard: "open mail")
        voice.listenAhead()
        XCTAssertEqual(engine.aheads, 1)
        voice.begin(source: .hold)
        XCTAssertEqual(engines.count, 1, "the hold continues on the engine that has been listening since the press")
        await eventually { engine.starts == 1 }
        XCTAssertEqual(engine.discards, 0)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.finish()
        await eventually { sent == ["open mail"] }
    }

    func testReleasingAHoldWhileTheMicrophoneIsStillStartingTranscribesWhatWasKept() async {
        let (voice, engine) = makeVoice(heard: "remind me at five")
        voice.listenAhead()
        voice.begin(source: .hold)
        XCTAssertEqual(voice.phase, .preparing)
        voice.finish()
        XCTAssertEqual(voice.phase, .finishing)
        await eventually { sent == ["remind me at five"] }
        XCTAssertEqual(engine.discards, 0)
    }

    func testReleasingBeforeTheModelIsReadyStillJustCancels() async {
        let (voice, engine) = makeVoice(heard: "ignored")
        voice.listenAhead()
        voice.begin(source: .hold)
        engine.emit(.preparing(0.2))
        await eventually { voice.modelProgress == 0.2 }
        voice.finish()
        XCTAssertEqual(voice.phase, .idle)
        await eventually { engine.discards == 1 }
        XCTAssertTrue(sent.isEmpty)
    }

    func testDiscardingAPressThrowsItAwayWithoutStartingATurn() async {
        let (voice, engine) = makeVoice(heard: "private words")
        voice.listenAhead()
        voice.discardAhead()
        await eventually { engine.discards == 1 }
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        voice.discardAhead()
        XCTAssertEqual(engine.discards, 1, "a second discard has nothing left to drop")
        XCTAssertTrue(sent.isEmpty)
    }

    func testAClickSessionNeverTakesAudioFromAPress() async {
        var made: [FakeEngine] = []
        let voice = VoiceController(makeEngine: { let engine = FakeEngine(); made.append(engine); return engine },
                                    send: { _ in true }, noticeDuration: .milliseconds(40))
        voice.listenAhead()
        voice.begin(source: .click)
        XCTAssertEqual(made.count, 2, "the click session starts on a fresh engine")
        await eventually { made[0].discards == 1 }
        XCTAssertEqual(made[0].starts, 0)
        XCTAssertEqual(made[1].starts, 1)
        voice.cancel()
    }

    func testNoPressIsArmedWhileASessionIsRunning() async {
        let (voice, engine) = makeVoice()
        voice.begin(source: .click)
        voice.listenAhead()
        XCTAssertEqual(engine.aheads, 0)
        voice.cancel()
    }

    func testEmptyOrWhitespaceTranscriptIsNeverSent() async {
        let (voice, engine) = makeVoice(heard: "  \n ")
        await listening(voice, engine)
        voice.finish()
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Didn't catch that.")
        XCTAssertTrue(sent.isEmpty)
        await eventually { voice.phase == .idle }
    }

    func testCancelReleasesTheEngineAndSendsNothing() async {
        let (voice, engine) = makeVoice(heard: "never sent")
        await listening(voice, engine)
        voice.cancel()
        XCTAssertEqual(voice.phase, .idle)
        await eventually { engine.stops == 1 }
        XCTAssertTrue(sent.isEmpty)
    }

    func testCancelTellsTheOwnerSoAPendingGlanceCanBeDropped() async {
        let (voice, engine) = makeVoice(heard: "never sent")
        var cancels = 0
        voice.onCancel = { cancels += 1 }
        await listening(voice, engine)
        voice.cancel()
        XCTAssertEqual(cancels, 1)
    }

    func testHearingNothingTellsTheOwnerSoAPendingGlanceCanBeDropped() async {
        let (voice, engine) = makeVoice(heard: "")
        var cancels = 0
        voice.onCancel = { cancels += 1 }
        await listening(voice, engine)
        voice.finish()
        await eventually { voice.phase == .notice }
        XCTAssertEqual(cancels, 1)
    }

    func testCancelWhileFinishingDropsTheTranscript() async {
        let (voice, engine) = makeVoice(heard: "late words")
        await listening(voice, engine)
        voice.finish()
        voice.cancel()
        XCTAssertEqual(voice.phase, .idle)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sent.isEmpty)
    }

    func testEngineFailureMidSessionShowsNoticeThenReturnsToIdle() async {
        let (voice, engine) = makeVoice()
        await listening(voice, engine)
        engine.emit(.failed(VoiceError.deviceChanged.localizedDescription))
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "The microphone changed. Try again.")
        await eventually { engine.stops == 1 }
        await eventually { voice.phase == .idle }
        XCTAssertNil(voice.notice)
    }

    func testStreamEndingByItselfIsAFailureNotAStuckListeningState() async {
        let (voice, engine) = makeVoice()
        await listening(voice, engine)
        engine.end()
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Voice input stopped unexpectedly.")
    }

    func testMicrophoneDeniedIsExplainedAndNothingIsSent() async {
        let (voice, engine) = makeVoice()
        voice.begin()
        engine.emit(.failure(of: VoiceError.micDenied))
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Mic access off")
        XCTAssertEqual(voice.noticeAction, .microphoneSettings)
        XCTAssertTrue(voice.noticeAction?.help.contains("Microphone access is off") == true)
        XCTAssertTrue(sent.isEmpty)
        await eventually { engine.stops == 1 }
    }

    func testANoticeWithAnActionOutlastsOneWithoutAndClearsItWhenItEnds() async {
        let (voice, engine) = makeVoice()
        voice.begin()
        engine.emit(.failure(of: VoiceError.micDenied))
        await eventually { voice.phase == .notice }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(voice.phase, .notice, "longer than the plain 40 ms")
        await eventually { voice.phase == .idle }
        XCTAssertNil(voice.noticeAction)
        XCTAssertEqual(TranscriptEvent.failure(of: VoiceError.micRestricted), .failed(VoiceError.micRestricted.localizedDescription), "Settings cannot lift a restriction")
    }

    func testBeginWorksWhileTheChatIsBusyAndTheWordsGoToSend() async {
        let (voice, engine) = makeVoice(heard: "also check beta")
        await listening(voice, engine)
        XCTAssertEqual(engines.count, 1)
        voice.finish()
        await eventually { voice.phase == .idle }
        XCTAssertEqual(sent, ["also check beta"])
    }

    private func makeHungVoice(stopLimit: Duration = .milliseconds(80)) -> (VoiceController, HangingEngine) {
        let engine = HangingEngine()
        let voice = VoiceController(makeEngine: { engine }, send: { [unowned self] in sent.append($0); return true },
                                    noticeDuration: .milliseconds(40), stopLimit: stopLimit)
        return (voice, engine)
    }

    func testFinishReachesIdleAndSendsTheStreamedWordsWhenTheEngineNeverFinishes() async {
        let (voice, engine) = makeHungVoice()
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        engine.emit(.partial("open the pod"))
        await eventually { voice.transcript == "open the pod" }
        voice.finish()
        XCTAssertEqual(voice.phase, .finishing)
        await eventually("finishing must not outlive the stop limit") { voice.phase == .idle }
        XCTAssertEqual(sent, ["open the pod"])
        XCTAssertEqual(engine.stops, 1)
    }

    func testAHungEngineWithNothingHeardEndsInTheNoticeThenIdle() async {
        let (voice, engine) = makeHungVoice()
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.finish()
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Didn't catch that.")
        await eventually { voice.phase == .idle }
        XCTAssertTrue(sent.isEmpty)
    }

    func testReleaseJustAfterListeningBeginsNeverStrandsTheSession() async {
        let (voice, engine) = makeHungVoice()
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.finish()
        await eventually { voice.phase == .idle }
        voice.begin(source: .hold)
        XCTAssertEqual(voice.phase, .preparing, "a stranded session would refuse the next press")
        voice.cancel()
    }

    func testReleaseBeforeTheEngineIsReadyStopsAHungEngineAndIsIdleAtOnce() async {
        let (voice, engine) = makeHungVoice()
        voice.begin(source: .hold)
        voice.finish()
        XCTAssertEqual(voice.phase, .idle)
        await eventually { engine.stops == 1 }
    }

    func testAnEngineFailureWhileFinishingStillEndsIdle() async {
        let (voice, engine) = makeHungVoice(stopLimit: .milliseconds(150))
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.finish()
        engine.emit(.failed("late failure"))
        await eventually(timeout: .seconds(2)) { voice.phase == .notice || voice.phase == .idle }
        await eventually { voice.phase == .idle }
    }

    func testBoundedReturnsTheResultWhenTheWorkFinishes() async {
        let value = await bounded(by: .seconds(1), fallback: "late") { "done" }
        XCTAssertEqual(value, "done")
    }

    func testBoundedGivesUpOnWorkThatNeverReturns() async {
        let started = ContinuousClock.now
        let value = await bounded(by: .milliseconds(60), fallback: "gave up") {
            await withCheckedContinuation { (_: CheckedContinuation<String, Never>) in }
        }
        XCTAssertEqual(value, "gave up")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    func testTheRealEngineStopsPromptlyWhenReleasedTheMomentItIsListening() async throws {
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "Needs a microphone grant; never prompts.")
        let engine = SpeechAnalyzerEngine(audio: VoiceAudioEngine())
        var events = engine.start(locale: .current).makeAsyncIterator()
        while let event = await events.next() {
            if case .listening = event { break }
            if case .failed = event { throw XCTSkip("The speech model or microphone is not usable here.") }
        }
        let started = ContinuousClock.now
        _ = await engine.stop()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
    }

    func testTheSessionRemembersWhatStartedIt() async {
        let (voice, engine) = makeVoice()
        await listening(voice, engine)
        XCTAssertEqual(voice.source, .click)
        voice.cancel()
        voice.begin(source: .hold)
        XCTAssertEqual(voice.source, .hold)
    }

    func testBeginWhileActiveIsIgnored() async {
        let (voice, engine) = makeVoice()
        await listening(voice, engine)
        voice.begin()
        voice.begin()
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(voice.phase, .listening)
    }

    func testRefusedSendKeepsTheUserInformed() async {
        let (voice, engine) = makeVoice(heard: "hello", accepts: false)
        await listening(voice, engine)
        voice.finish()
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Couldn't send. Your words are in the composer.")
        XCTAssertEqual(sent, ["hello"])
    }

    func testNewSessionStartsCleanAfterANotice() async {
        let (voice, engine) = makeVoice()
        voice.begin()
        engine.emit(.failed("boom"))
        await eventually { voice.phase == .notice }
        voice.begin()
        XCTAssertEqual(voice.phase, .preparing)
        XCTAssertNil(voice.notice)
        XCTAssertEqual(voice.transcript, "")
    }

    func testDictationNeverClobbersADraftAndIsKeptWhenItCannotBeSent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-voice-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        try XCTSkipIf(chat.core.canChat, "A usable model would start a real reply.")
        chat.input = "half typed"
        XCTAssertFalse(chat.sendDictation("spoken words"))
        XCTAssertEqual(chat.input, "half typed spoken words")
        XCTAssertEqual(chat.phase, .idle)
    }
}
