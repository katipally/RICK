@testable import Rick
import XCTest

@MainActor
final class DictationTests: XCTestCase {
    private final class Fake: TextInserter {
        let works: Bool
        var calls = 0
        init(works: Bool) { self.works = works }
        func insert(_ text: String, into field: FocusedField) async -> Bool { calls += 1; return works }
    }

    private func field(secure: Bool = false, app: String = "Notes") -> FocusedField {
        FocusedField(pid: 1, bundleID: "com.example.\(app)", appName: app, windowTitle: nil, isSecure: secure, element: nil)
    }

    func testDictationKeyMayNotMatchTheVoiceKey() {
        XCTAssertTrue(PushToTalkKey.option.conflicts(with: .option))
        XCTAssertTrue(PushToTalkKey.option.conflicts(with: .rightOption))
        XCTAssertTrue(PushToTalkKey.rightOption.conflicts(with: .option))
        XCTAssertFalse(PushToTalkKey.option.conflicts(with: .control))
        XCTAssertFalse(PushToTalkKey.control.conflicts(with: .fn))
    }

    func testDefaultDictationKeyIsFreeOfTheDefaultVoiceKey() {
        let defaults = (PushToTalkKey(rawValue: "control"), PushToTalkKey.option)
        XCTAssertFalse(defaults.0!.conflicts(with: defaults.1))
    }

    func testLadderStopsAtTheFirstInserterThatLands() async {
        let (first, second, third) = (Fake(works: false), Fake(works: true), Fake(works: true))
        let step = await DictationController.insert("hi", into: field(), using: [first, second, third])
        XCTAssertEqual(step, 1)
        XCTAssertEqual([first.calls, second.calls, third.calls], [1, 1, 0])
    }

    func testLadderReportsFailureWhenNothingLands() async {
        let step = await DictationController.insert("hi", into: field(), using: [Fake(works: false), Fake(works: false)])
        XCTAssertNil(step)
    }

    func testSecureFieldsAndSensitiveAppsAreRefused() {
        XCTAssertNotNil(DictationController.refusal(for: field(secure: true), sensitive: false))
        XCTAssertNotNil(DictationController.refusal(for: field(), sensitive: true))
        XCTAssertNotNil(DictationController.refusal(for: nil, sensitive: false))
        XCTAssertNil(DictationController.refusal(for: field(), sensitive: false))
    }

    func testLandedNeedsTheFieldToChange() {
        XCTAssertTrue(DictationController.landed("hello", before: "a ", after: "a hello"))
        XCTAssertTrue(DictationController.landed("hello", before: nil, after: "Hello,"))
        XCTAssertFalse(DictationController.landed("hello", before: "a", after: "a"))
        XCTAssertFalse(DictationController.landed("hello", before: "abc", after: "ab"))
    }

    func testSlowCleanupInsertsTheRawWords() async {
        let slow: DictationController.Cleaner = { _, _ in try? await Task.sleep(for: .seconds(5)); return "never" }
        let started = ContinuousClock.now
        let text = await DictationController.prepared("um hello there", cleanup: true, screen: nil, dictionary: [], timeout: .milliseconds(50), cleaner: slow)
        XCTAssertEqual(text, "um hello there")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testFailedOrAbsentCleanupInsertsTheRawWords() async {
        let none: DictationController.Cleaner = { _, _ in nil }
        let failed = await DictationController.prepared(" hello ", cleanup: true, screen: nil, dictionary: [], timeout: .seconds(1), cleaner: none)
        XCTAssertEqual(failed, "hello")
        let off = await DictationController.prepared("hello", cleanup: false, screen: nil, dictionary: [], timeout: .seconds(1), cleaner: { _, _ in "changed" })
        XCTAssertEqual(off, "hello")
    }

    func testCleanupThatBalloonsIsIgnoredAndTheDictionaryStillApplies() async {
        let long: DictationController.Cleaner = { _, _ in String(repeating: "x", count: 500) }
        let text = await DictationController.prepared("ask kubernetes", cleanup: true, screen: nil, dictionary: ["Kubernetes"], timeout: .seconds(1), cleaner: long)
        XCTAssertEqual(text, "ask Kubernetes")
    }
}
