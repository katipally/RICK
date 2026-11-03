@testable import Rick
import RChat
import XCTest

@MainActor private final class FakeSpeech: SpeechOutput {
    var said: [String] = []
    var stops = 0
    var isSpeaking = false
    let level: Float = 0
    func speak(_ text: String) async -> Bool { said.append(text); return true }
    func enqueue(_ text: String) { said.append(text) }
    func drained() async -> Bool { true }
    func stop() { stops += 1 }
}

private final class FakeVoice: NeuralVoiceEngine, @unchecked Sendable {
    var fails = false
    var unloads = 0
    func speak(_ text: String, emit: @MainActor @Sendable ([Float]) throws -> Void) async throws {
        if fails { throw URLError(.cannotLoadFromNetwork) }
    }
    func unload() async { unloads += 1 }
}

@MainActor final class NeuralSpeechOutputTests: XCTestCase {
    private func output(ready: Bool, voice: FakeVoice = FakeVoice(), idle: Duration = .seconds(60)) -> (NeuralSpeechOutput, FakeSpeech, FakeVoice) {
        let system = FakeSpeech()
        return (NeuralSpeechOutput(fallback: system, engine: voice, idleLimit: idle, ready: { ready }), system, voice)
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

    func testStopAlsoStopsTheSystemVoice() {
        let (speech, system, _) = output(ready: true)
        speech.stop()
        XCTAssertEqual(system.stops, 1)
    }

    func testIdleModelIsReleased() async throws {
        let (speech, _, voice) = output(ready: true, idle: .milliseconds(20))
        _ = await speech.speak("hello")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(voice.unloads, 1)
    }
}
