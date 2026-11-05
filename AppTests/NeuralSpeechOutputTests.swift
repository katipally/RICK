@testable import Rick
import RChat
import XCTest

@MainActor private final class FakeSpeech: SpeechOutput {
    var said: [String] = []
    var stops = 0
    var isSpeaking = false
    var ducks: [Bool] = []
    let level: Float = 0
    var levelIsLoudness = false
    func speak(_ text: String) async -> Bool { said.append(text); return true }
    func enqueue(_ text: String) { said.append(text) }
    func drained() async -> Bool { true }
    func stop() { stops += 1 }
    func duck(_ on: Bool) { ducks.append(on) }
}

private final class FakeVoice: NeuralVoiceEngine, @unchecked Sendable {
    var fails = false
    var asked: [String] = []
    var unloads = 0
    func speak(_ text: String, emit: @MainActor @Sendable ([Float]) throws -> Void) async throws {
        asked.append(text)
        if fails { throw URLError(.cannotLoadFromNetwork) }
    }
    func unload() async { unloads += 1 }
}

@MainActor final class NeuralSpeechOutputTests: XCTestCase {
    private func output(ready: Bool, voice: FakeVoice = FakeVoice(), idle: Duration = .seconds(60)) -> (NeuralSpeechOutput, FakeSpeech, FakeVoice) {
        let system = FakeSpeech()
        let audio = VoiceAudioEngine(graph: FakeAudioGraph(), idleGrace: .milliseconds(20))
        return (NeuralSpeechOutput(fallback: system, engine: voice, audio: audio, idleLimit: idle, ready: { ready }), system, voice)
    }

    func testSystemVoiceSpeaksWhenTheNaturalVoiceIsNotReady() async {
        let (speech, system, _) = output(ready: false)
        let said = await speech.speak("hello")
        XCTAssertTrue(said)
        XCTAssertEqual(system.said, ["hello"])
    }

    func testSystemVoiceSpeaksWhenTheNaturalVoiceFailsBeforeASound() async {
        let voice = FakeVoice()
        voice.fails = true
        let (speech, system, _) = output(ready: true, voice: voice)
        let said = await speech.speak("hello")
        XCTAssertTrue(said)
        XCTAssertEqual(system.said, ["hello"])
    }

    func testSystemVoiceSpeaksWhenTheNaturalVoiceMakesNoAudio() async {
        let (speech, system, _) = output(ready: true)
        _ = await speech.speak("hello")
        XCTAssertEqual(system.said, ["hello"])
    }

    func testALineInALanguageTheNaturalVoiceDoesNotSpeakGoesToTheSystemVoiceWithoutAsking() async {
        let (speech, system, voice) = output(ready: true)
        let german = "Das Wetter ist heute wunderbar, deshalb gehen wir am Fluss entlang spazieren."
        _ = await speech.speak(german)
        XCTAssertEqual(system.said, [german])
        XCTAssertEqual(voice.asked, [])
    }

    func testAnEnglishLineStillGoesToTheNaturalVoiceFirst() async {
        let (speech, _, voice) = output(ready: true)
        let english = "The weather is lovely today, so we are going to walk along the river."
        _ = await speech.speak(english)
        XCTAssertEqual(voice.asked, [english])
    }

    func testALaterLineInAnotherLanguageHandsTheRestOfTheRunToTheSystemVoice() async {
        let (speech, system, voice) = output(ready: true)
        let english = "The weather is lovely today, so we are going to walk along the river."
        let german = "Das Wetter ist heute wunderbar, deshalb gehen wir am Fluss entlang spazieren."
        speech.enqueue(english)
        speech.enqueue(german)
        _ = await speech.drained()
        XCTAssertEqual(voice.asked, [english], "the German line is never made by the natural voice")
        XCTAssertTrue(system.said.contains(german))
    }

    func testPrewarmWarmsTheSharedEngine() async {
        let graph = FakeAudioGraph()
        let speech = NeuralSpeechOutput(fallback: FakeSpeech(), engine: FakeVoice(), audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20)), ready: { true })
        speech.prewarm()
        await eventually("the engine started") { graph.starts.count == 1 }
    }

    func testStopAlsoStopsTheSystemVoice() {
        let (speech, system, _) = output(ready: true)
        speech.stop()
        XCTAssertEqual(system.stops, 1)
    }

    func testStopBringsTheSystemVoiceBackFromADuck() {
        let (speech, system, _) = output(ready: true)
        speech.duck(true)
        speech.stop()
        XCTAssertEqual(system.ducks, [true, false])
    }

    func testTheLevelIsALoudnessOnlyWhileTheNaturalVoicePlays() {
        let (speech, _, _) = output(ready: false)
        XCTAssertFalse(speech.levelIsLoudness)
    }

    func testTheLevelIsALoudnessWhenTheSystemVoiceFallbackSaysSo() {
        let (speech, system, _) = output(ready: false)
        system.levelIsLoudness = true
        XCTAssertTrue(speech.levelIsLoudness)
    }

    func testIdleModelIsReleased() async throws {
        let (speech, _, voice) = output(ready: true, idle: .milliseconds(20))
        _ = await speech.speak("hello")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(voice.unloads, 1)
    }
}
