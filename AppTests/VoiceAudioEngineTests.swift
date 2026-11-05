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
    private var recorded = (starts: [Start](), stops: 0, scheduled: [(token: UInt64, frames: Int)](), cancels: 0, volumes: [Float]())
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
    var volumes: [Float] { lock.withLock { recorded.volumes } }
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
    func setVolume(_ volume: Float) { lock.withLock { recorded.volumes.append(volume) } }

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

    private func makeEngine(listens: Bool = false) -> VoiceAudioEngine {
        graph = FakeAudioGraph()
        return VoiceAudioEngine(graph: graph, idleGrace: grace, listensWhileSpeaking: { listens })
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
        let (bands, wake, capture) = (Listener(), Listener(), Listener())
        let first = try await engine.listen(bands.make)
        let second = try await engine.listen(wake.make)
        let third = try await engine.listen(capture.make)
        XCTAssertEqual(graph.starts.count, 1, "three users share one start")
        graph.hear()
        graph.hear()
        XCTAssertEqual([bands.count, wake.count, capture.count], [2, 2, 2])
        second.release()
        graph.hear()
        XCTAssertEqual([bands.count, wake.count, capture.count], [3, 2, 3])
        first.release()
        third.release()
        graph.hear()
        XCTAssertEqual([bands.count, wake.count, capture.count], [3, 2, 3])
    }

    func testTheMicrophoneStopsAfterTheLastSubscriberLeaves() async throws {
        let engine = makeEngine()
        let lease = try await engine.listen(Listener().make)
        lease.release()
        await eventually { graph.stops == 1 && !engine.isRunning }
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

    func testSpeakingWhileSpeakingOverRickIsOnIsStartedWithTheMicrophone() async {
        let engine = makeEngine(listens: true)
        let lease = engine.acquireSpeaking()
        await engine.settled()
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: true, input: true)])
        lease.release()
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

    func testTheDuckSurvivesARebuild() async {
        let engine = makeEngine()
        let lease = engine.acquireSpeaking()
        await engine.settled()
        engine.duck(true)
        XCTAssertEqual(graph.volumes, [0.2])
        graph.reconfigure()
        await eventually { graph.starts.count == 2 && graph.volumes == [0.2, 0.2] }
        engine.duck(false)
        XCTAssertEqual(graph.volumes.last, 1)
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

    func testPrewarmOpensTheMicrophoneOnlyWhenSpeakingOverRickNeedsIt() async {
        let engine = makeEngine(listens: true)
        engine.prewarm()
        await engine.settled()
        XCTAssertEqual(graph.starts, [.init(voiceProcessing: true, input: true)], "speech will listen, so the engine starts as it would for speech")
    }

    func testALeaseThatIsDroppedWithoutReleaseStillLetsTheEngineStop() async {
        let engine = makeEngine()
        _ = engine.acquireSpeaking()
        await eventually { graph.stops == 1 }
    }
}

@MainActor
private final class FakeDirect: DirectSpeaker {
    var onWord: ((AVSpeechUtterance, NSRange) -> Void)?
    var onFinish: ((AVSpeechUtterance) -> Void)?
    private(set) var spoken: [AVSpeechUtterance] = []
    private(set) var stops = 0
    private var waiting: [AVSpeechUtterance] = []

    func speak(_ utterance: AVSpeechUtterance) { spoken.append(utterance); waiting.append(utterance) }
    func stop() { stops += 1; waiting = [] }
    func finishAll() { let done = waiting; waiting = []; for utterance in done { onFinish?(utterance) } }
}

private final class SpySynthesizer: AVSpeechSynthesizer {
    private(set) var stops = 0

    override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stops += 1
        return super.stopSpeaking(at: boundary)
    }
}

@MainActor
final class SpeechSynthesizerOutputTests: XCTestCase {
    private func make(playInstantly: Bool) throws -> (SpeechSynthesizerOutput, FakeAudioGraph) {
        try XCTSkipIf(AVSpeechSynthesisVoice.speechVoices().isEmpty, "No system voice on this Mac.")
        let graph = FakeAudioGraph()
        if playInstantly { graph.playInstantly() }
        return (SpeechSynthesizerOutput(audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20))), graph)
    }

    private func frames(_ graph: FakeAudioGraph) -> Int { graph.scheduled.reduce(0) { $0 + $1.frames } }

    func testALineIsRenderedAndPlayedThroughTheSharedEngineAndItsLevelIsALoudness() async throws {
        let (speech, graph) = try make(playInstantly: true)
        XCTAssertTrue(speech.levelIsLoudness)
        let said = await speech.speak("Hello there.")
        XCTAssertTrue(said)
        XCTAssertFalse(speech.isSpeaking)
        XCTAssertGreaterThan(frames(graph), 12_000, "at least half a second of audio at the engine's rate")
        await eventually("the engine is released") { graph.stops == 1 }
    }

    func testQueuedLinesAreAllPlayedAndTheQueueDrains() async throws {
        let (speech, graph) = try make(playInstantly: true)
        speech.enqueue("First line.")
        let one = await speech.drained()
        let single = frames(graph)
        speech.enqueue("First line.")
        speech.enqueue("Second line.")
        speech.enqueue("Third line.")
        let three = await speech.drained()
        XCTAssertTrue(one && three)
        XCTAssertGreaterThan(frames(graph) - single, single * 2, "three lines carry more audio than one")
        XCTAssertFalse(speech.isSpeaking)
    }

    func testWordsAreTimedOnTheClockOfTheirAudioAndSetThePace() async throws {
        let (speech, _) = try make(playInstantly: true)
        XCTAssertEqual(speech.wordsPerSecond, SpeechPace.typical)
        _ = await speech.speak("Here is a sentence with quite a few words in it, said a little slowly.")
        await eventually("the word marks reach the pace", timeout: .seconds(8)) { speech.wordsPerSecond != SpeechPace.typical }
        speech.stop()
    }

    private func makeFailing() throws -> (SpeechSynthesizerOutput, FakeAudioGraph, FakeDirect) {
        try XCTSkipIf(AVSpeechSynthesisVoice.speechVoices().isEmpty, "No system voice on this Mac.")
        let graph = FakeAudioGraph()
        graph.failEverything()
        let direct = FakeDirect()
        return (SpeechSynthesizerOutput(audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20)), direct: direct), graph, direct)
    }

    func testWhenTheEngineCannotStartTheLinesAreStillSpokenStraightToTheDefaultOutputInOrder() async throws {
        let (speech, graph, direct) = try makeFailing()
        XCTAssertTrue(speech.levelIsLoudness)
        speech.enqueue("First line.")
        speech.enqueue("Second line.")
        let drained = Task { await speech.drained() }
        await eventually("both lines reach the direct speaker") { direct.spoken.count == 2 }
        XCTAssertEqual(direct.spoken.map(\.speechString), ["First line.", "Second line."])
        XCTAssertTrue(speech.isSpeaking)
        XCTAssertFalse(speech.levelIsLoudness, "straight to the speakers cannot be measured, so barge-in leans on the word pulse")
        XCTAssertGreaterThan(speech.level, 0)
        XCTAssertTrue(graph.scheduled.isEmpty, "nothing was played through the engine")
        speech.enqueue("Third line.")
        XCTAssertEqual(direct.spoken.last?.speechString, "Third line.", "a line queued while falling back goes the same way")
        direct.finishAll()
        let said = await drained.value
        XCTAssertTrue(said)
        XCTAssertFalse(speech.isSpeaking)
        XCTAssertTrue(speech.levelIsLoudness, "the next stretch tries the engine again")
    }

    func testSpeakReturnsTrueOnceTheDirectSpeakerFinishesAndWordsSetThePace() async throws {
        let (speech, _, direct) = try makeFailing()
        let saying = Task { await speech.speak("One two three four five six.") }
        await eventually("spoken directly") { !direct.spoken.isEmpty }
        let utterance = try XCTUnwrap(direct.spoken.first)
        direct.onWord?(utterance, NSRange(location: 0, length: 3))
        try await Task.sleep(for: .milliseconds(300))
        direct.onWord?(utterance, NSRange(location: 4, length: 3))
        direct.finishAll()
        let said = await saying.value
        XCTAssertTrue(said)
        XCTAssertNotEqual(speech.wordsPerSecond, SpeechPace.typical)
    }

    func testStopCutsDirectSpeechAndTheNextStretchIsNotDirectUnlessTheEngineFailsAgain() async throws {
        let (speech, _, direct) = try makeFailing()
        let saying = Task { await speech.speak("A line.") }
        await eventually("spoken directly") { !direct.spoken.isEmpty }
        speech.stop()
        let said = await saying.value
        XCTAssertFalse(said)
        XCTAssertEqual(direct.stops, 1)
        XCTAssertFalse(speech.isSpeaking)
        XCTAssertTrue(speech.levelIsLoudness)
    }

    func testAWorkingEngineNeverUsesTheDirectSpeaker() async throws {
        try XCTSkipIf(AVSpeechSynthesisVoice.speechVoices().isEmpty, "No system voice on this Mac.")
        let graph = FakeAudioGraph()
        graph.playInstantly()
        let direct = FakeDirect()
        let speech = SpeechSynthesizerOutput(audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20)), direct: direct)
        let said = await speech.speak("Hello there.")
        XCTAssertTrue(said)
        XCTAssertTrue(direct.spoken.isEmpty)
    }

    func testALineInAnotherLanguageIsSpokenWithAVoiceForThatLanguage() async throws {
        let (speech, _, direct) = try makeFailing()
        let chosen = AVSpeechSynthesisVoice(language: nil)?.language
        try XCTSkipIf(!AVSpeechSynthesisVoice.speechVoices().contains { VoicePicker.code($0.language) == "de" } || chosen.map(VoicePicker.code) == "de", "No German voice, or it is the chosen one.")
        speech.enqueue("Das ist ein langer deutscher Satz, damit die Sprache sicher erkannt wird.")
        await eventually("spoken directly") { !direct.spoken.isEmpty }
        XCTAssertEqual(direct.spoken.first?.voice.map { VoicePicker.code($0.language) }, "de")
        speech.stop()
    }

    func testPrewarmWarmsTheSharedEngineForSpeech() async throws {
        let (speech, graph) = try make(playInstantly: false)
        speech.prewarm()
        await eventually("the engine started") { graph.starts == [.init(voiceProcessing: false, input: false)] }
    }

    func testStopCutsTheRenderAndTheNextLineIsWrittenByAFreshSynthesizer() async throws {
        try XCTSkipIf(AVSpeechSynthesisVoice.speechVoices().isEmpty, "No system voice on this Mac.")
        let graph = FakeAudioGraph()
        var made: [SpySynthesizer] = []
        let speech = SpeechSynthesizerOutput(audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20)), makeSynthesizer: {
            let spy = SpySynthesizer()
            made.append(spy)
            return spy
        })
        let waiting = Task { await speech.speak(String(repeating: "A long sentence that takes a while to render and to say. ", count: 80)) }
        await eventually("the render is under way") { !graph.scheduled.isEmpty }
        speech.stop()
        let cut = await waiting.value
        XCTAssertFalse(cut)
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].stops, 1, "the render that was running is stopped")

        graph.playInstantly()
        let before = frames(graph)
        let said = await speech.speak("Hello there.")
        XCTAssertTrue(said, "the line that follows is not clobbered by the stop before it")
        XCTAssertGreaterThan(frames(graph) - before, 12_000)
        XCTAssertEqual(made.count, 2, "one fresh synthesizer for the stretch")
        XCTAssertEqual(made[1].stops, 0)
        let again = await speech.speak("Hello again.")
        XCTAssertTrue(again)
        speech.stop()
        XCTAssertEqual(made.count, 2, "a finished render is not stopped and its synthesizer is reused")
        XCTAssertEqual(made[1].stops, 0)
    }

    private static let sentence = "The quick brown fox jumps over the lazy dog while the bright morning sun rises above the quiet hills and a gentle wind moves through the tall green grass beside the old stone wall near the river."

    /// A line is rendered through a graph that plays nothing by itself; the test reports `heard` of its buffers as played, then the engine dies for good.
    private func dieAfter(hearing heard: Int) async throws -> (spoken: [String], line: String) {
        try XCTSkipIf(AVSpeechSynthesisVoice.speechVoices().isEmpty, "No system voice on this Mac.")
        let graph = FakeAudioGraph()
        let direct = FakeDirect()
        let speech = SpeechSynthesizerOutput(audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20)), direct: direct)
        speech.enqueue(Self.sentence)
        speech.enqueue("Second line.")
        await eventually("the line is rendered and handed to the engine", timeout: .seconds(8)) { graph.scheduled.count >= 20 }
        for buffer in graph.scheduled.prefix(heard) { graph.finishPlaying(buffer.token) }
        try await Task.sleep(for: .milliseconds(100))
        graph.failEverything()
        graph.reconfigure()
        await eventually("the direct speaker takes over", timeout: .seconds(4)) { direct.spoken.count == 2 }
        speech.stop()
        return (direct.spoken.map(\.speechString), Self.sentence)
    }

    func testWhenTheEngineDiesMidLineTheDirectSpeakerGetsOnlyTheWordsNotYetPlayed() async throws {
        let (spoken, line) = try await dieAfter(hearing: 10)
        XCTAssertEqual(spoken.count, 2)
        XCTAssertTrue(line.hasSuffix(spoken[0]) && spoken[0] != line, "the tail of the line, not all of it")
        let skipped = line.count - spoken[0].count
        XCTAssertTrue(skipped > 0 && skipped < line.count / 2, "about a second of speech was heard")
        XCTAssertEqual(line[line.index(line.startIndex, offsetBy: skipped - 1)], " ", "it resumes at a word")
        XCTAssertEqual(spoken[1], "Second line.", "a line that never began is spoken whole")
    }

    func testTheMoreWasPlayedTheLaterTheLineResumes() async throws {
        let (little, line) = try await dieAfter(hearing: 5)
        let (more, _) = try await dieAfter(hearing: 15)
        XCTAssertGreaterThan(line.count - more[0].count, line.count - little[0].count)
    }

    func testAnEngineThatDiesBeforeAnythingWasHeardRepeatsTheWholeLine() async throws {
        let (spoken, line) = try await dieAfter(hearing: 0)
        XCTAssertEqual(spoken, [line, "Second line."])
    }

    func testStopCutsTheAudioAndReleasesWhoeverWasWaiting() async throws {
        let (speech, graph) = try make(playInstantly: false)
        let waiting = Task { await speech.speak("A longer sentence that takes a few seconds to say, so it is still playing when it is cut off.") }
        await eventually("audio was handed over") { !graph.scheduled.isEmpty }
        XCTAssertTrue(speech.isSpeaking)
        speech.stop()
        let said = await waiting.value
        XCTAssertFalse(said)
        XCTAssertFalse(speech.isSpeaking)
        XCTAssertEqual(graph.cancels, 1)
        XCTAssertEqual(speech.level, 0)
    }
}

final class VoicePickerTests: XCTestCase {
    private func picker(preferred: [String] = ["en-US"], chosen: String? = "en-US", hears: (String, Double)? = nil) -> VoicePicker {
        VoicePicker(preferred: preferred, chosen: chosen, recognize: { _ in hears.map { (language: $0.0, confidence: $0.1) } })
    }

    func testTheChosenVoiceSpeaksWhateverItsLanguageMatches() {
        XCTAssertNil(picker(hears: ("en", 0.95)).language(for: "Hello there."))
        XCTAssertNil(picker(preferred: ["en-GB"], chosen: "en-GB", hears: ("en", 0.9)).language(for: "Hello there."))
    }

    func testAConfidentOtherLanguageIsSpokenInItsOwnVoice() {
        XCTAssertEqual(picker(hears: ("de", 0.9)).language(for: "Guten Tag."), "de")
    }

    func testTheRegionTheUserPrefersIsKeptWhenTheyListTheLanguage() {
        XCTAssertEqual(picker(preferred: ["en-GB", "pt-BR"], chosen: "en-GB", hears: ("pt", 0.9)).language(for: "Bom dia."), "pt-BR")
    }

    func testAnUnsureRecognizerNeverSwitchesTheVoice() {
        XCTAssertNil(picker(hears: ("de", 0.4)).language(for: "OK"), "falls back to the first preferred language, which the chosen voice speaks")
        XCTAssertEqual(picker(preferred: ["fr-FR"], chosen: "en-US", hears: ("de", 0.4)).language(for: "OK"), "fr-FR", "falls back to the first preferred language")
        XCTAssertNil(picker(hears: nil).language(for: ""))
    }

    func testWithNothingKnownTheSystemChoosesTheVoice() {
        XCTAssertNil(picker(preferred: [], chosen: nil, hears: nil).language(for: "Hello"))
        XCTAssertEqual(picker(preferred: [], chosen: nil, hears: ("es", 0.9)).language(for: "Hola"), "es")
    }

    func testRegionAndScriptDoNotMakeTheSameLanguageDiffer() {
        XCTAssertEqual(VoicePicker.code("zh-Hans-US"), "zh")
        XCTAssertEqual(VoicePicker.code("en_GB"), "en")
        XCTAssertNil(picker(preferred: ["zh-Hans-US"], chosen: "zh-CN", hears: ("zh-Hans", 0.9)).language(for: "你好"))
    }

    func testOnlyTheStartOfAVeryLongLineIsRead() {
        var seen = 0
        let long = VoicePicker(preferred: ["en-US"], chosen: "en-US", recognize: { seen = $0.count; return nil })
        _ = long.language(for: String(repeating: "word ", count: 100_000))
        XCTAssertEqual(seen, 400)
    }

    func testTheRealRecognizerTellsEnglishFromGermanAndDoubtsOneWord() {
        let real = VoicePicker(preferred: ["en-US"], chosen: "en-US")
        XCTAssertEqual(real.target(for: "The weather is lovely today, so we are going to walk along the river."), "en")
        XCTAssertEqual(real.target(for: "Das Wetter ist heute wunderbar, deshalb gehen wir am Fluss entlang spazieren."), "de")
        XCTAssertEqual(real.language(for: "Das Wetter ist heute wunderbar, deshalb gehen wir am Fluss entlang spazieren."), "de")
        XCTAssertNil(real.language(for: "The weather is lovely today, so we are going to walk along the river."))
    }
}
