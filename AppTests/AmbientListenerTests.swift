@testable import Rick
import Foundation
import XCTest

final class FakeAmbient: AmbientAudio, @unchecked Sendable {
    private let lock = NSLock()
    private let output: AsyncStream<AmbientEvent>.Continuation
    private let events: AsyncStream<AmbientEvent>
    private var stopped = 0

    init() { (events, output) = AsyncStream<AmbientEvent>.makeStream() }

    var stops: Int { lock.withLock { stopped } }
    func emit(_ event: AmbientEvent) { output.yield(event) }
    func start() -> AsyncStream<AmbientEvent> { events }
    func stop() { lock.withLock { stopped += 1 }; output.finish() }
}

@MainActor
final class AmbientListenerTests: XCTestCase {
    private static let step = 0.02
    private var sources: [FakeAmbient] = []
    private var settings = HandsFreeSettings(bargeIn: true)
    private var problem: String?
    private var voiceIdle = true
    private var speaking = false
    private var level: Float = 0.8
    private var measured = true
    private var echoMode: EchoMode?
    private var ducks: [Bool] = []
    private var barged = 0
    private var clock = 0.0
    private var listener: AmbientListener!

    override func setUp() async throws {
        listener = AmbientListener(makeSource: { [unowned self] in
            let source = FakeAmbient()
            sources.append(source)
            return source
        }, settings: { [unowned self] in settings }, problem: { [unowned self] in problem }, voiceIdle: { [unowned self] in voiceIdle },
           speaking: { [unowned self] in speaking }, speakerLevel: { [unowned self] in level }, duck: { [unowned self] in ducks.append($0) },
           speakerMeasured: { [unowned self] in measured }, echoMode: { [unowned self] in echoMode }, poll: .milliseconds(20))
        listener.onBargeIn = { [unowned self] in barged += 1; speaking = false }
    }

    override func tearDown() async throws {
        settings = HandsFreeSettings()
        listener.apply()
    }

    /// Frames of speech bands, loud when `voice`, one per step, in time order.
    private func feed(_ source: FakeAmbient, voice: Bool, for seconds: Double, loudness: Float = -20) {
        for _ in 0 ..< Int((seconds / Self.step).rounded()) {
            source.emit(.frame(Bands(repeating: voice ? 0.6 : 0), loudness: loudness, at: clock))
            clock += Self.step
        }
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    func testTheMicrophoneStaysClosedWithSpeakOverRickOff() async {
        settings = HandsFreeSettings()
        listener.apply()
        await settle()
        XCTAssertTrue(sources.isEmpty)
        XCTAssertEqual(listener.status, .off)
    }

    func testTurningSpeakOverRickOffReleasesTheMicrophoneAtOnce() async {
        speaking = true
        listener.apply()
        XCTAssertEqual(sources.count, 1)
        settings.bargeIn = false
        listener.apply()
        await eventually(timeout: .seconds(1)) { sources[0].stops == 1 }
        XCTAssertEqual(listener.status, .off)
    }

    func testItPausesWhileACaptureRunsAndOpensOnlyWhileRickSpeaks() async {
        speaking = true
        listener.apply()
        XCTAssertEqual(sources.count, 1)
        voiceIdle = false
        listener.reconcile()
        await eventually { sources[0].stops == 1 }
        XCTAssertEqual(listener.status, .paused("Paused while you talk."))
        voiceIdle = true
        speaking = false
        listener.reconcile()
        XCTAssertEqual(listener.status, .paused("Listens while Rick speaks."))
        XCTAssertEqual(sources.count, 1, "nothing is playing, so the microphone stays closed")
        speaking = true
        listener.reconcile()
        XCTAssertEqual(sources.count, 2)
        XCTAssertEqual(listener.status, .listening)
    }

    func testAMicrophoneProblemShowsItsMessageAndOpensNothing() async {
        problem = "Microphone access is off for Rick."
        listener.apply()
        XCTAssertTrue(sources.isEmpty)
        XCTAssertEqual(listener.status, .unavailable("Microphone access is off for Rick."))
    }

    func testAFailedMicrophoneWaitsBeforeItTriesAgain() async {
        speaking = true
        listener.apply()
        sources[0].emit(.failed("The microphone changed. Try again."))
        await eventually { listener.status == .unavailable("The microphone changed. Try again.") }
        listener.reconcile()
        XCTAssertEqual(sources.count, 1, "the retry delay has not passed")
        listener.apply()
        XCTAssertEqual(sources.count, 1, "a settings write that changes no voice switch keeps the delay")
        settings = HandsFreeSettings()
        listener.apply()
        settings = HandsFreeSettings(bargeIn: true)
        listener.apply()
        XCTAssertEqual(sources.count, 2, "a changed switch tries at once")
    }

    func testSpeakingOverRickNeedsTheSwitchAndOnlyOpensWhileRickSpeaks() async {
        settings = HandsFreeSettings()
        speaking = true
        listener.apply()
        XCTAssertTrue(sources.isEmpty, "the switch is off")
        settings = HandsFreeSettings(bargeIn: true)
        speaking = false
        listener.apply()
        XCTAssertTrue(sources.isEmpty, "nothing is playing")
        speaking = true
        listener.reconcile()
        XCTAssertEqual(sources.count, 1)
    }

    func testVoiceLouderThanRicksOwnEchoForAQuarterSecondDucksThenCutsItOff() async {
        settings = HandsFreeSettings(bargeIn: true)
        speaking = true
        listener.apply()
        feed(sources[0], voice: true, for: 0.5, loudness: -30)
        await settle()
        XCTAssertEqual(barged, 0, "the echo alone is not the person")
        XCTAssertTrue(ducks.isEmpty)
        feed(sources[0], voice: true, for: 0.5, loudness: -10)
        await eventually { barged == 1 }
        XCTAssertEqual(ducks.first, true, "the voice dropped before it was cut")
        await eventually { sources[0].stops == 1 }
    }

    func testWithoutEchoCancellationAVoiceEightDecibelsAboveTheEchoIsStillTheEcho() async {
        settings = HandsFreeSettings(bargeIn: true)
        speaking = true
        listener.apply()
        feed(sources[0], voice: true, for: 0.5, loudness: -30)
        feed(sources[0], voice: true, for: 0.6, loudness: -22)
        await settle()
        XCTAssertEqual(barged, 0)
        XCTAssertNil(listener.bargeInMode)
    }

    func testWithEchoCancellationAVoiceEightDecibelsAboveWhatIsLeftOfTheEchoCutsRickOff() async {
        echoMode = .cancelling
        settings = HandsFreeSettings(bargeIn: true)
        speaking = true
        listener.apply()
        feed(sources[0], voice: true, for: 0.5, loudness: -30)
        feed(sources[0], voice: true, for: 0.6, loudness: -22)
        await eventually { barged == 1 }
        XCTAssertEqual(listener.bargeInMode, .cancelling)
    }

    func testOverTheSystemVoiceOnlyAVoiceAboveTheFixedFloorCutsItOffWhateverThePulseSays() async {
        settings = HandsFreeSettings(bargeIn: true)
        measured = false
        level = 0
        speaking = true
        listener.apply()
        feed(sources[0], voice: true, for: 0.6, loudness: -35)
        await settle()
        XCTAssertEqual(barged, 0, "between words the pulse is silent, but a quiet voice is still not enough")
        level = 0.9
        feed(sources[0], voice: true, for: 0.6, loudness: -20)
        await eventually { barged == 1 }
    }

    func testABargeInLeavesTheOutputUnduckedEvenThoughNothingIsSpeakingAnymore() async {
        settings = HandsFreeSettings(bargeIn: true)
        speaking = true
        listener.apply()
        feed(sources[0], voice: true, for: 0.4, loudness: -30)
        feed(sources[0], voice: true, for: 0.5, loudness: -10)
        await eventually { barged == 1 }
        XCTAssertEqual(ducks, [true, false])
    }

    func testAShortBurstOverRickDucksButDoesNotCutItOffAndTheVoiceComesBack() async {
        settings = HandsFreeSettings(bargeIn: true)
        speaking = true
        listener.apply()
        feed(sources[0], voice: true, for: 0.4, loudness: -30)
        feed(sources[0], voice: true, for: 0.12, loudness: -10)
        feed(sources[0], voice: true, for: 1, loudness: -30)
        await eventually { ducks == [true, false] }
        XCTAssertEqual(barged, 0)
    }
}

final class VoiceActivityTests: XCTestCase {
    private func run(_ activity: inout VoiceActivity, active: Bool, from start: Double, to end: Double) -> [(Double, VoiceActivity.Event)] {
        var seen: [(Double, VoiceActivity.Event)] = []
        var time = start
        while time <= end + 1e-9 {
            if let event = activity.feed(active: active, at: time) { seen.append((time, event)) }
            time += 0.02
        }
        return seen
    }

    func testSilenceThenVoiceBeginsAfterTheOnsetAndSilenceThenEndsAfterTheHangover() {
        var activity = VoiceActivity(onset: 0.09, quiet: 0.5)
        XCTAssertTrue(run(&activity, active: false, from: 0, to: 1).isEmpty)
        let began = run(&activity, active: true, from: 1, to: 1.5)
        XCTAssertEqual(began.map(\.1), [.began])
        XCTAssertEqual(began[0].0, 1.1, accuracy: 0.001)
        XCTAssertTrue(activity.speaking)
        let ended = run(&activity, active: false, from: 1.52, to: 3)
        XCTAssertEqual(ended.map(\.1), [.ended])
        XCTAssertFalse(activity.speaking)
    }

    func testADipInsideTheHangoverKeepsTheVoice() {
        var activity = VoiceActivity(onset: 0, quiet: 0.5)
        XCTAssertEqual(run(&activity, active: true, from: 0, to: 0.1).map(\.1), [.began])
        XCTAssertTrue(run(&activity, active: false, from: 0.12, to: 0.4).isEmpty)
        XCTAssertTrue(run(&activity, active: true, from: 0.42, to: 0.6).isEmpty)
        XCTAssertTrue(activity.speaking)
    }

    func testAGapLongerThanTheBridgeRestartsTheOnsetButAShortOneDoesNot() {
        var activity = VoiceActivity(onset: 0.3, quiet: 0.5, bridge: 0.1)
        _ = run(&activity, active: true, from: 0, to: 0.2)
        _ = run(&activity, active: false, from: 0.22, to: 0.28)
        XCTAssertEqual(run(&activity, active: true, from: 0.3, to: 0.4).map(\.1), [.began], "a 60 ms dip was bridged")

        activity = VoiceActivity(onset: 0.3, quiet: 0.5, bridge: 0.1)
        _ = run(&activity, active: true, from: 0, to: 0.2)
        _ = run(&activity, active: false, from: 0.22, to: 0.5)
        XCTAssertTrue(run(&activity, active: true, from: 0.52, to: 0.7).isEmpty, "a long gap started the onset over")
    }
}

final class EchoGateTests: XCTestCase {
    func testTheCancelledMarginIsSmallerThanTheBasicOne() {
        var basic = EchoGate()
        var cancelled = EchoGate()
        cancelled.margin = EchoGate.cancelledMargin
        for _ in 0 ..< 10 {
            _ = basic.isActive(loudness: -30, speakerLevel: 0.8, voiceLike: true)
            _ = cancelled.isActive(loudness: -30, speakerLevel: 0.8, voiceLike: true)
        }
        XCTAssertFalse(basic.isActive(loudness: -22, speakerLevel: 0.8, voiceLike: true))
        XCTAssertTrue(cancelled.isActive(loudness: -22, speakerLevel: 0.8, voiceLike: true))
    }

    func testItLearnsTheEchoThenFlagsOnlyWhatIsWellAboveIt() {
        var gate = EchoGate()
        for _ in 0 ..< 10 { XCTAssertFalse(gate.isActive(loudness: -30, speakerLevel: 0.8, voiceLike: true)) }
        XCTAssertFalse(gate.isActive(loudness: -28, speakerLevel: 0.8, voiceLike: true), "a little above the echo is still the echo")
        XCTAssertTrue(gate.isActive(loudness: -10, speakerLevel: 0.8, voiceLike: true))
    }

    func testWhenTheSpeakerLevelIsOnlyAWordPulseAFixedFloorReplacesTheLearnedEcho() {
        var gate = EchoGate()
        for level: Float in [0, 0.9, 0.1, 0.8, 0.02] {
            XCTAssertFalse(gate.isActive(loudness: -40, speakerLevel: level, measured: false, voiceLike: true), "below the floor at any pulse")
            XCTAssertFalse(gate.isActive(loudness: -20, speakerLevel: level, measured: false, voiceLike: false), "needs a voice-like frame")
            XCTAssertTrue(gate.isActive(loudness: -20, speakerLevel: level, measured: false, voiceLike: true), "above the floor at any pulse")
        }
    }

    func testWithoutPlaybackTheVoiceTestDecidesAndNothingBelowTheNoiseFloorCounts() {
        var gate = EchoGate()
        XCTAssertTrue(gate.isActive(loudness: -30, speakerLevel: 0, voiceLike: true))
        XCTAssertFalse(gate.isActive(loudness: -30, speakerLevel: 0, voiceLike: false))
        XCTAssertFalse(gate.isActive(loudness: -60, speakerLevel: 0, voiceLike: true))
    }
}

final class SystemPresenceTests: XCTestCase {
    /// Quit waits on code that reads presence while the main thread is parked, so the read must not need the main thread.
    func testPresenceReadsFromAnotherThreadWhileTheMainThreadIsBlocked() {
        let presence = SystemPresence()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async { _ = presence.reason; done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
    }
}
