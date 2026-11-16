@testable import Rick
import XCTest

@MainActor
final class DictationTests: XCTestCase {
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
