@testable import Rick
import AVFoundation
import RChat
import XCTest

/// A graph with no hardware. It records what the engine asks of it, and lets a test play the part of the microphone and the speakers.
final class FakeAudioGraph: AudioGraph, @unchecked Sendable {
    struct Start: Equatable {
        let voiceProcessing: Bool
        let input: Bool
    }

    private let lock = NSLock()
    private var recorded = (starts: [Start](), stops: 0, scheduled: [(token: UInt64, frames: Int)](), cancels: 0)
    private var hooks: AudioHooks?
    private var autoPlay = false
    private var voiceProcessingFails = false
    private var inputMissing = false
    private var allFail = false
    private var disturbsStart = false
    private let inputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    var starts: [Start] { lock.withLock { recorded.starts } }
    var stops: Int { lock.withLock { recorded.stops } }
    var scheduled: [(token: UInt64, frames: Int)] { lock.withLock { recorded.scheduled } }
    var cancels: Int { lock.withLock { recorded.cancels } }
    func failVoiceProcessing() { lock.withLock { voiceProcessingFails = true } }
    func removeMicrophone() { lock.withLock { inputMissing = true } }
    func failEverything() { lock.withLock { allFail = true } }
    /// Reports every scheduled buffer as heard at once.
    func playInstantly() { lock.withLock { autoPlay = true } }

    /// Makes the next start report a reconfiguration while it is still starting.
    func reconfigureWhileStarting() { lock.withLock { disturbsStart = true } }

    func start(voiceProcessing: Bool, hooks: AudioHooks) async throws -> AVAudioFormat? {
        if lock.withLock({ disturbsStart }) {
            hooks.changed()
            try? await Task.sleep(for: .milliseconds(30))
        }
        try lock.withLock {
            recorded.starts.append(Start(voiceProcessing: voiceProcessing, input: hooks.input != nil))
            if allFail || voiceProcessing && voiceProcessingFails { throw URLError(.cannotConnectToHost) }
            if hooks.input != nil, inputMissing { throw VoiceError.noInput }
            self.hooks = hooks
        }
        return hooks.input == nil ? nil : inputFormat
    }

    func stop() async { lock.withLock { recorded.stops += 1; hooks = nil } }

    func schedule(_ buffer: AVAudioPCMBuffer, token: UInt64) {
        lock.withLock { recorded.scheduled.append((token, Int(buffer.frameLength))) }
        if lock.withLock({ autoPlay }) { finishPlaying(token) }
    }

    func cancelScheduled() { lock.withLock { recorded.cancels += 1 } }

    func hear(_ samples: Int = 480) {
        guard let tap = lock.withLock({ hooks?.input }), let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples)
        tap(buffer, AVAudioTime(hostTime: 0))
    }

    func finishPlaying(_ token: UInt64) { lock.withLock { hooks?.played }?(token) }
    func meter(_ rms: Float) { lock.withLock { hooks?.level }?(rms) }
    func reconfigure() { lock.withLock { hooks?.changed }?() }
}

@MainActor
final class VoiceAudioEngineTests: XCTestCase {
    private let grace = Duration.milliseconds(40)
    private var graph = FakeAudioGraph()

    private func makeEngine() -> VoiceAudioEngine {
        graph = FakeAudioGraph()
        return VoiceAudioEngine(graph: graph, idleGrace: grace)
    }

    private func buffer(frames: Int = 2400) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: VoiceAudioEngine.playbackFormat, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    /// A handler that counts what it is given.
    private final class Listener: @unchecked Sendable {
        private let lock = NSLock()
        private var buffers = 0
        private var formats: [Double] = []
        var count: Int { lock.withLock { buffers } }
        var rates: [Double] { lock.withLock { formats } }
        func make(_ format: AVAudioFormat) -> InputHandler {
            lock.withLock { formats.append(format.sampleRate) }
            return { [self] _, _ in lock.withLock { buffers += 1 } }
        }
    }

    func testSpeechStartsTheEngineWithoutTheMicrophoneAndItStopsOnceNothingNeedsIt() async {
        let engine = makeEngine()
        let lease = engine.acquireSpeaking()
        await engine.settled()
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: false, input: false)], "playing speech alone never opens the microphone")
        XCTAssertTrue(engine.isRunning)
        lease.release()
        await eventually("stops after the grace") { graph.stops == 1 && !engine.isRunning }
    }

    func testALeaseReleasedWhileAStartIsDisturbedStillLeavesTheEngineStopped() async {
        let engine = makeEngine()
        graph.reconfigureWhileStarting()
        engine.acquireSpeaking().release()
        await eventually("the graph that finished starting is stopped") { graph.stops >= 1 && !engine.isRunning }
    }

    func testTheEngineStaysWarmThroughTheGraceForTheNextUser() async {
        let engine = makeEngine()
        engine.acquireSpeaking().release()
        await engine.settled()
        let next = engine.acquireSpeaking()
        try? await Task.sleep(for: grace * 3)
        XCTAssertEqual(graph.stops, 0, "a new lease inside the grace keeps it running")
        XCTAssertEqual(graph.starts.count, 1)
        next.release()
    }

    func testTheMicrophoneStartsWithVoiceProcessingAndSaysSo() async throws {
        let engine = makeEngine()
        let listener = Listener()
        let lease = try await engine.listen(listener.make)
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: true, input: true)])
        XCTAssertEqual(engine.echo, .cancelling)
        XCTAssertEqual(listener.rates, [48_000])
        lease.release()
    }

    func testWithoutVoiceProcessingTheMicrophoneStillOpensAndTheModeIsBasic() async throws {
        let engine = makeEngine()
        graph.failVoiceProcessing()
        let listener = Listener()
        let lease = try await engine.listen(listener.make)
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: true, input: true), .init(voiceProcessing: false, input: true)])
        XCTAssertEqual(engine.echo, .basic)
        graph.hear()
        XCTAssertEqual(listener.count, 1)
        lease.release()
    }

    func testOneTapReachesEverySubscriberUntilItLetsGo() async throws {
        let engine = makeEngine()
        let (bands, dictation, capture) = (Listener(), Listener(), Listener())
        let first = try await engine.listen(bands.make)
        let second = try await engine.listen(dictation.make)
        let third = try await engine.listen(capture.make)
        XCTAssertEqual(graph.starts.count, 1, "three users share one start")
        graph.hear()
        graph.hear()
        XCTAssertEqual([bands.count, dictation.count, capture.count], [2, 2, 2])
        second.release()
        graph.hear()
        XCTAssertEqual([bands.count, dictation.count, capture.count], [3, 2, 3])
        first.release()
        third.release()
        graph.hear()
        XCTAssertEqual([bands.count, dictation.count, capture.count], [3, 2, 3])
    }

    func testTheMicrophoneStopsAfterTheLastSubscriberLeaves() async throws {
        let engine = makeEngine()
        let lease = try await engine.listen(Listener().make)
        lease.release()
        await eventually { graph.stops == 1 && !engine.isRunning }
    }

    func testTheMicrophoneGoesOutTheMomentItsLastUserLetsGoWithoutTheWarmWindow() async throws {
        graph = FakeAudioGraph()
        let engine = VoiceAudioEngine(graph: graph)
        try await engine.listen(Listener().make).release()
        await eventually("well inside the ten second window") { graph.stops == 1 && !engine.isRunning }
    }

    func testSpeechThatOutlastsTheMicrophoneRunsWithoutIt() async throws {
        let engine = makeEngine()
        let speech = engine.acquireSpeaking()
        engine.play(buffer()) {}
        await engine.settled()
        let lease = try await engine.listen(Listener().make)
        lease.release()
        await eventually("rebuilt for speech only") { graph.starts.last == .init(voiceProcessing: false, input: false) && graph.starts.count == 3 }
        XCTAssertFalse(engine.hasMicrophone)
        XCTAssertTrue(engine.isRunning)
        speech.release()
    }

    func testAMicrophoneWantedWhileSpeakingRestartsTheEngineAndTheSpeechGoesOn() async throws {
        let engine = makeEngine()
        let speech = engine.acquireSpeaking()
        var heard = 0
        engine.play(buffer()) { heard += 1 }
        await engine.settled()
        let firstToken = graph.scheduled[0].token
        let lease = try await engine.listen(Listener().make)
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: false, input: false), .init(voiceProcessing: true, input: true)])
        XCTAssertEqual(graph.scheduled.count, 2, "the buffer that had not played was queued again")
        let resumed = graph.scheduled[1].token
        XCTAssertNotEqual(resumed, firstToken)
        graph.finishPlaying(firstToken)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard, 0, "the old graph's late report is ignored")
        graph.finishPlaying(resumed)
        await eventually { heard == 1 }
        lease.release()
        speech.release()
    }

    func testAChangeOfDeviceRebuildsTheEngineAndWhatWasQueuedStillPlays() async {
        let engine = makeEngine()
        let lease = engine.acquireSpeaking()
        var heard = 0
        engine.play(buffer()) { heard += 1 }
        await engine.settled()
        graph.reconfigure()
        await eventually("rebuilt") { graph.starts.count == 2 && graph.scheduled.count == 2 }
        graph.finishPlaying(graph.scheduled[1].token)
        await eventually { heard == 1 }
        lease.release()
    }

    func testVoiceProcessingThatKeepsRestartingIsGivenUp() async throws {
        let engine = makeEngine()
        let lease = try await engine.listen(Listener().make)
        for round in 2 ... 5 {
            graph.reconfigure()
            await eventually("restart \(round)") { graph.starts.count == round }
        }
        XCTAssertEqual(graph.starts.last, .init(voiceProcessing: false, input: true), "the last rebuild runs without it")
        XCTAssertEqual(engine.echo, .basic)
        lease.release()
    }

    func testAnEngineThatCannotStartFailsTheMicrophoneAndTellsSpeechItWillNotPlay() async {
        let engine = makeEngine()
        graph.failEverything()
        do {
            _ = try await engine.listen(Listener().make)
            XCTFail("listen should throw")
        } catch {}
        let lease = engine.acquireSpeaking()
        var heard = 0
        engine.play(buffer()) { heard += 1 }
        await eventually("dropped as played so nothing waits for it") { heard == 1 }
        XCTAssertNotNil(engine.failure)
        lease.release()
    }

    func testAMissingMicrophoneFailsListeningButSpeechStillPlays() async {
        let engine = makeEngine()
        graph.removeMicrophone()
        let speech = engine.acquireSpeaking()
        await engine.settled()
        do {
            _ = try await engine.listen(Listener().make)
            XCTFail("listen should throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, VoiceError.noInput.localizedDescription)
        }
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(graph.starts.last, .init(voiceProcessing: false, input: false), "speech was left running without the microphone")
        speech.release()
    }

    func testCancelledSpeechNeverReportsAsHeard() async {
        let engine = makeEngine()
        let lease = engine.acquireSpeaking()
        var heard = 0
        engine.play(buffer()) { heard += 1 }
        await engine.settled()
        let token = graph.scheduled[0].token
        engine.cancelPlayback()
        XCTAssertEqual(graph.cancels, 1)
        graph.finishPlaying(token)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard, 0)
        lease.release()
    }

    func testTheLevelFollowsTheMeterOnlyWhileSomethingPlaysAndFallsToZero() async {
        let engine = makeEngine()
        let lease = engine.acquireSpeaking()
        engine.play(buffer()) {}
        await engine.settled()
        graph.meter(0.1)
        await eventually { engine.level > 0 }
        engine.cancelPlayback()
        XCTAssertEqual(engine.level, 0)
        graph.meter(0.1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.level, 0, "audio still in the pipe after a cancel does not lift it")
        lease.release()
    }

    func testTheRealEngineStartsPlaysWhatItIsGivenAndStopsWhenReleased() async throws {
        let engine = VoiceAudioEngine(idleGrace: .milliseconds(50))
        let lease = engine.acquireSpeaking()
        await engine.settled()
        try XCTSkipIf(!engine.isRunning, "No audio output on this Mac: \(String(describing: engine.failure))")
        let tone = buffer(frames: 4800)
        for index in 0 ..< 4800 { tone.floatChannelData![0][index] = 0.001 * sin(Float(index) * 0.1) }
        var heard = false
        engine.play(tone) { heard = true }
        await eventually("the player reports it played", timeout: .seconds(3)) { heard }
        lease.release()
        await eventually("the hardware is released", timeout: .seconds(3)) { !engine.isRunning }
    }

    func testTheRealMicrophoneDeliversMonoBuffersAndSaysWhichModeItRuns() async throws {
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "Needs a microphone grant; never prompts.")
        let engine = VoiceAudioEngine(idleGrace: .milliseconds(50))
        let listener = Listener()
        let lease: AudioLease
        do { lease = try await engine.listen(listener.make) } catch { throw XCTSkip("The microphone is not usable here: \(error)") }
        await eventually("buffers arrive", timeout: .seconds(5)) { listener.count > 0 }
        XCTAssertNotNil(engine.echo)
        let speech = engine.acquireSpeaking()
        var heard = false
        engine.play(buffer(frames: 4800)) { heard = true }
        await eventually("speech plays on the engine that listens", timeout: .seconds(3)) { heard }
        speech.release()
        lease.release()
        await eventually("the hardware is released", timeout: .seconds(3)) { !engine.isRunning }
    }

    func testReleasingALeaseTwiceIsHarmless() async {
        let engine = makeEngine()
        let lease = engine.acquireSpeaking()
        let other = engine.acquireSpeaking()
        lease.release()
        lease.release()
        await engine.settled()
        try? await Task.sleep(for: grace * 3)
        XCTAssertEqual(graph.stops, 0, "the other lease still holds the engine")
        other.release()
    }

    func testPrewarmStartsTheEngineForSpeechAndTheNextLeaseInsideTheGraceReusesIt() async {
        let engine = makeEngine()
        engine.prewarm()
        await engine.settled()
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: false, input: false)], "warming for speech never opens the microphone")
        let speech = engine.acquireSpeaking()
        await engine.settled()
        XCTAssertEqual(graph.starts.count, 1, "the warm engine is reused")
        XCTAssertEqual(graph.stops, 0)
        speech.release()
    }

    func testPrewarmThatIsNotFollowedBySpeechStopsAfterTheIdleGrace() async {
        let engine = makeEngine()
        engine.prewarm()
        await eventually("stops after the grace") { graph.stops == 1 && !engine.isRunning }
        XCTAssertEqual(graph.starts.count, 1)
    }

    func testTheEngineStaysWarmForTenSecondsByDefault() async {
        XCTAssertEqual(VoiceAudioEngine.warmWindow, .seconds(10))
        graph = FakeAudioGraph()
        let engine = VoiceAudioEngine(graph: graph)
        engine.acquireSpeaking().release()
        await engine.settled()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(graph.stops, 0, "well inside the warm window")
        XCTAssertTrue(engine.isRunning)
        engine.coolDown()
        await eventually("cooling down stops it without waiting out the window") { graph.stops == 1 && !engine.isRunning }
    }

    func testCoolingDownWhileALeaseIsHeldStopsTheEngineWhenItIsReleased() async throws {
        let engine = makeEngine()
        let lease = try await engine.listen { _ in { _, _ in } }
        engine.coolDown()
        XCTAssertEqual(graph.stops, 0, "the lease still holds it")
        lease.release()
        await eventually("the microphone goes out with the lease") { graph.stops == 1 && !engine.isRunning }
        XCTAssertFalse(engine.hasMicrophone)
    }

    func testALeaseTakenAfterCoolingDownKeepsTheEngineWarmAgain() async {
        let engine = makeEngine()
        let first = engine.acquireSpeaking()
        await engine.settled()
        engine.coolDown()
        let second = engine.acquireSpeaking()
        first.release()
        second.release()
        try? await Task.sleep(for: .milliseconds(10))
        await engine.settled()
        XCTAssertEqual(graph.stops, 0, "the next user inside the window got the warm engine back")
        XCTAssertTrue(engine.isRunning)
    }

    func testAPlainMicrophoneRunsWithoutVoiceProcessingAndGetsItBackWhenDictationLeaves() async throws {
        let engine = makeEngine()
        let press = try await engine.listen(echo: .whileSpeaking, Listener().make)
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: false, input: true)])
        XCTAssertNil(engine.echo, "only dictation says how it tells voices apart")
        let dictation = try await engine.listen(Listener().make)
        XCTAssertEqual(graph.starts.last, .init(voiceProcessing: true, input: true), "dictation wins")
        dictation.release()
        await eventually("back to plain, not left processing") { graph.starts.last == .init(voiceProcessing: false, input: true) && graph.starts.count == 3 }
        press.release()
    }

    func testAPressOpensAPlainMicrophoneUnlessASpokenReplyIsUnderWay() async throws {
        let quiet = makeEngine()
        try await quiet.listen(echo: .whileSpeaking, Listener().make).release()
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: false, input: true)])

        let playing = makeEngine()
        let speech = playing.acquireSpeaking()
        playing.play(buffer()) {}
        try await playing.listen(echo: .whileSpeaking, Listener().make).release()
        XCTAssertEqual(graph.starts.last, .init(voiceProcessing: true, input: true))
        speech.release()

        let making = makeEngine()
        let firstLine = making.acquireSpeaking()
        try await making.listen(echo: .whileSpeaking, Listener().make).release()
        XCTAssertEqual(graph.starts.last, .init(voiceProcessing: true, input: true), "the first line is still being made, so nothing is queued yet")
        firstLine.release()

        let between = makeEngine()
        between.replyUnderWay = { true }
        try await between.listen(echo: .whileSpeaking, Listener().make).release()
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: true, input: true)], "between two sentences of a spoken reply nothing plays or is being made")
    }

    func testALeaseThatIsDroppedWithoutReleaseStillLetsTheEngineStop() async {
        let engine = makeEngine()
        _ = engine.acquireSpeaking()
        await eventually { graph.stops == 1 }
    }
}

final class AudioRelayTests: XCTestCase {
    /// 1 kHz, so one 125 ms slot holds 125 frames.
    private let format = AVAudioFormat(standardFormatWithSampleRate: 1_000, channels: 1)!

    private func buffer(_ values: [Float]) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count))!
        buffer.frameLength = AVAudioFrameCount(values.count)
        values.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: values.count) }
        return buffer
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [(first: Float, frames: Int, sampleTime: AVAudioFramePosition)] = []
        var heard: [(first: Float, frames: Int, sampleTime: AVAudioFramePosition)] { lock.withLock { got } }
        func take(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
            lock.withLock { got.append((buffer.floatChannelData![0][0], Int(buffer.frameLength), time.sampleTime)) }
        }
    }

    func testBuffersArriveInOrderOffTheAudioThreadAndALongOneIsSplitWithItsTimes() async throws {
        let sink = Sink()
        let relay = try XCTUnwrap(AudioRelay(format: format, priority: .userInitiated, process: sink.take))
        relay.push(buffer([1, 1]), AVAudioTime(sampleTime: 0, atRate: 1_000))
        relay.push(buffer((0..<300).map { $0 < 125 ? 2 : $0 < 250 ? 3 : 4 }), AVAudioTime(sampleTime: 2, atRate: 1_000))
        await relay.close()
        XCTAssertEqual(sink.heard.map(\.first), [1, 2, 3, 4])
        XCTAssertEqual(sink.heard.map(\.frames), [2, 125, 125, 50])
        XCTAssertEqual(sink.heard.map(\.sampleTime), [0, 2, 127, 252])
    }

    func testWhenAnalysisFallsBehindTheNewestAudioIsDroppedAndNothingIsReordered() async throws {
        let sink = Sink()
        let gate = DispatchSemaphore(value: 0)
        let relay = try XCTUnwrap(AudioRelay(format: format, priority: .userInitiated) { buffer, time in
            if buffer.floatChannelData![0][0] == 0 { gate.wait() }
            sink.take(buffer, time)
        })
        for value in 0..<(AudioRelay.capacity + 5) { relay.push(buffer([Float(value)]), AVAudioTime(sampleTime: AVAudioFramePosition(value), atRate: 1_000)) }
        gate.signal()
        await relay.close()
        XCTAssertEqual(sink.heard.map(\.first), (0..<AudioRelay.capacity).map { Float($0) })
    }

    func testClosingTwiceIsHarmlessAndAClosedRelayTakesNothing() async throws {
        let sink = Sink()
        let relay = try XCTUnwrap(AudioRelay(format: format, priority: .userInitiated, process: sink.take))
        await relay.close()
        relay.push(buffer([7]), AVAudioTime(sampleTime: 0, atRate: 1_000))
        await relay.close()
        XCTAssertTrue(sink.heard.isEmpty)
    }
}
