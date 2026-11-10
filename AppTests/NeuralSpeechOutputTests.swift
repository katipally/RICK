@testable import Rick
import RChat
import XCTest

private final class FakeVoice: NeuralVoiceEngine, @unchecked Sendable {
    var loadFails = false
    var speakFails = false
    var loadDelay = Duration.zero
    var loads = 0
    var asked: [String] = []
    var unloads = 0
    func load() async throws {
        loads += 1
        try await Task.sleep(for: loadDelay)
        if loadFails { throw URLError(.cannotLoadFromNetwork) }
    }
    func speak(_ text: String, emit: @MainActor @Sendable ([Float]) throws -> Void) async throws {
        asked.append(text)
        if speakFails { throw URLError(.cannotLoadFromNetwork) }
    }
    func unload() async { unloads += 1 }
}

@MainActor private final class Reports {
    var count = 0
    var busy = false
}

@MainActor final class NeuralSpeechOutputTests: XCTestCase {
    private func output(ready: Bool = true, voice: FakeVoice = FakeVoice(), idle: Duration = .seconds(60), reports: Reports = Reports()) -> (NeuralSpeechOutput, FakeVoice, Reports) {
        let audio = VoiceAudioEngine(graph: FakeAudioGraph(), idleGrace: .milliseconds(20))
        let speech = NeuralSpeechOutput(engine: voice, audio: audio, idleLimit: idle, ready: { ready }, busy: { reports.busy }, loadFailed: { _ in reports.count += 1 })
        return (speech, voice, reports)
    }

    func testNothingIsSaidWhenTheVoiceIsNotInstalled() async {
        let (speech, voice, _) = output(ready: false)
        let said = await speech.speak("hello")
        XCTAssertFalse(said)
        XCTAssertEqual(voice.asked, [])
        XCTAssertFalse(speech.isSpeaking)
    }

    func testALineQueuedWhileTheModelLoadsWaitsForIt() async throws {
        let voice = FakeVoice()
        voice.loadDelay = .milliseconds(150)
        let (speech, _, _) = output(voice: voice)
        speech.enqueue("hello")
        speech.enqueue("again")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(voice.asked, [])
        XCTAssertTrue(speech.isSpeaking)
        _ = await speech.drained()
        XCTAssertEqual(voice.asked, ["hello", "again"])
    }

    func testAModelThatCannotLoadSaysNothingAndIsReported() async {
        let voice = FakeVoice()
        voice.loadFails = true
        let (speech, _, reports) = output(voice: voice)
        speech.enqueue("hello")
        speech.enqueue("again")
        let said = await speech.drained()
        XCTAssertFalse(said)
        XCTAssertEqual(voice.asked, [])
        XCTAssertEqual(reports.count, 1)
        XCTAssertFalse(speech.isSpeaking)
    }

    func testALineThatFailsOrMakesNoSoundDoesNotStopTheOnesAfterIt() async {
        let voice = FakeVoice()
        voice.speakFails = true
        let (speech, _, reports) = output(voice: voice)
        speech.enqueue("one")
        speech.enqueue("two")
        let said = await speech.drained()
        XCTAssertFalse(said)
        XCTAssertEqual(voice.asked, ["one", "two"])
        XCTAssertEqual(reports.count, 0)
    }

    func testEveryLanguageGoesToTheNaturalVoice() async {
        let (speech, voice, _) = output()
        let english = "The weather is lovely today, so we are going to walk along the river."
        let german = "Das Wetter ist heute wunderbar, deshalb gehen wir am Fluss entlang spazieren."
        speech.enqueue(english)
        speech.enqueue(german)
        _ = await speech.drained()
        XCTAssertEqual(voice.asked, [english, german])
    }

    func testPrewarmWarmsTheSharedEngineAndTheModel() async {
        let graph = FakeAudioGraph()
        let voice = FakeVoice()
        let speech = NeuralSpeechOutput(engine: voice, audio: VoiceAudioEngine(graph: graph, idleGrace: .milliseconds(20)), ready: { true })
        speech.prewarm()
        await eventually("the engine started") { graph.starts.count == 1 }
        await eventually("the model loaded") { voice.loads == 1 }
    }

    func testPrewarmDoesNotLoadAModelThatIsNotInstalled() async throws {
        let (speech, voice, _) = output(ready: false)
        speech.prewarm()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(voice.loads, 0)
    }

    func testTheLevelIsNotALoudnessWhileNothingPlays() {
        let (speech, _, _) = output()
        XCTAssertFalse(speech.levelIsLoudness)
    }

    func testIdleModelIsReleased() async throws {
        let (speech, voice, _) = output(idle: .milliseconds(20))
        _ = await speech.speak("hello")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(voice.unloads, 1)
    }

    func testTheModelStaysLoadedWhileATurnIsInFlight() async throws {
        let reports = Reports()
        reports.busy = true
        let (speech, voice, _) = output(idle: .milliseconds(20), reports: reports)
        speech.prewarm()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(voice.unloads, 0)
        reports.busy = false
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(voice.unloads, 1)
    }

    func testAPrewarmThatIsNotFollowedBySpeechIsReleasedToo() async throws {
        let (speech, voice, _) = output(idle: .milliseconds(20))
        speech.prewarm()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(voice.unloads, 1)
    }
}

@MainActor final class ReplyLanguageTests: XCTestCase {
    private let spanish = "Hola, he terminado de organizar tus archivos. Ahora puedes encontrar todo en la carpeta de documentos, ordenado por fecha y por tipo."
    private let hindi = "मैंने आपकी सभी फ़ाइलें व्यवस्थित कर दी हैं और अब आप उन्हें दस्तावेज़ फ़ोल्डर में पा सकते हैं। सब कुछ तारीख़ और प्रकार के अनुसार रखा गया है।"
    private let japanese = "ファイルの整理が完了しました。すべてのファイルはドキュメントフォルダにあります。日付と種類ごとに並べてありますので、必要なときにすぐ見つかります。"

    private func run(_ reply: String, stream: Bool = false) -> (SpokenReplies, RecordingSpeech) {
        let speech = RecordingSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        if stream { replies.feed(run: 1, event: .textSnapshot(text: reply)) }
        replies.settled(run: 1, reply: reply)
        return (replies, speech)
    }

    func testShortEnglishLinesAreAlwaysSpoken() {
        for line in ["OK.", "Sure!", "Done, 3 files.", "Yes.", "No problem."] {
            let (replies, speech) = run(line)
            XCTAssertEqual(speech.said, [line], line)
            XCTAssertNotNil(replies.voice, line)
        }
    }

    func testAForeignReplyIsNotSpokenAndTheTextKeepsItsOwnPace() {
        for text in [spanish, hindi, japanese] {
            for streamed in [false, true] {
                let (replies, speech) = run(text, stream: streamed)
                XCTAssertEqual(speech.said, [], text)
                XCTAssertNil(replies.voice, text)
                XCTAssertFalse(replies.isSpeaking, text)
                XCTAssertFalse(replies.replied, text)
            }
        }
    }

    func testAnEnglishReplyWithAFrenchNameIsSpoken() {
        let (_, speech) = run("I moved the report to the Café de Flore folder and renamed it Étienne Lefèvre's résumé.")
        XCTAssertFalse(speech.said.isEmpty)
    }

    func testStreamingEnglishIsSpokenBeforeTheReplyEnds() {
        let speech = RecordingSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: .textSnapshot(text: "I looked through the folder and sorted every file by date. Then I checked the names. "))
        XCTAssertFalse(speech.said.isEmpty)
        XCTAssertNotNil(replies.voice)
    }

    func testAReplyThatTurnsForeignAfterItStartedStopsCleanly() {
        let speech = RecordingSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        let opening = "Hola, ya esta. Listo ahora. "
        replies.feed(run: 1, event: .textSnapshot(text: opening))
        XCTAssertTrue(replies.isSpeaking)
        replies.feed(run: 1, event: .textSnapshot(text: opening + spanish))
        XCTAssertFalse(replies.isSpeaking)
        XCTAssertNil(replies.voice)
        XCTAssertEqual(speech.stops, 1)
    }

    func testAnnouncementsInAnotherLanguageStayOnScreen() {
        let speech = RecordingSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.announce(spanish)
        XCTAssertEqual(speech.said, [])
        replies.announce("Your task Weekly report finished.")
        XCTAssertEqual(speech.said, ["Your task Weekly report finished."])
    }
}
