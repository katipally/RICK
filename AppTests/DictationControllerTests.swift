@testable import Rick
import RHome
import RStore
import XCTest

@MainActor
final class DictationControllerTests: XCTestCase {
    private struct Fake: TextInserter {
        let lands: Bool
        let log: Log
        let name: String
        func insert(_ text: String, into field: FocusedField) async -> Bool { log.add(name); return lands }
    }
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }
    private func field(secure: Bool = false, app: String = "Notes") -> FocusedField {
        FocusedField(pid: 1, bundleID: "com.example.\(app)", appName: app, windowTitle: nil, isSecure: secure, element: nil)
    }

    func testKeyConflictIsRefusedBothWays() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-dict-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.setVoice(enabled: true, key: .option)
        XCTAssertThrowsError(try core.setDictation { $0.key = PushToTalkKey.option.rawValue })
        XCTAssertThrowsError(try core.setDictation { $0.key = PushToTalkKey.rightOption.rawValue })
        try core.setDictation { $0.key = PushToTalkKey.control.rawValue }
        XCTAssertThrowsError(try core.setVoice(enabled: true, key: .control))
    }

    func testLadderStopsAtTheFirstInserterThatLands() async {
        let log = Log()
        let rungs: [any TextInserter] = [Fake(lands: false, log: log, name: "ax"), Fake(lands: true, log: log, name: "paste"), Fake(lands: true, log: log, name: "type")]
        let used = await DictationController.insert("hi", into: field(), using: rungs)
        XCTAssertEqual(used, 1)
        XCTAssertEqual(log.all, ["ax", "paste"])
    }

    func testLadderReportsNoneWhenEveryRungFails() async {
        let log = Log()
        let rungs: [any TextInserter] = [Fake(lands: false, log: log, name: "ax"), Fake(lands: false, log: log, name: "paste"), Fake(lands: false, log: log, name: "type")]
        let used = await DictationController.insert("hi", into: field(), using: rungs)
        XCTAssertNil(used)
        XCTAssertEqual(log.all, ["ax", "paste", "type"])
    }

    func testSlowCleanupFallsBackToRawText() async {
        let text = await DictationController.prepared("um hello there", cleanup: true, screen: nil, dictionary: [], timeout: .milliseconds(50)) { _, _ in
            try? await Task.sleep(for: .seconds(5))
            return "Hello there."
        }
        XCTAssertEqual(text, "um hello there")
    }

    func testFastCleanupIsUsedAndOffMeansUntouched() async {
        let cleaned = await DictationController.prepared("um hello", cleanup: true, screen: nil, dictionary: [], timeout: .seconds(2)) { _, _ in "Hello." }
        XCTAssertEqual(cleaned, "Hello.")
        let raw = await DictationController.prepared("um hello", cleanup: false, screen: nil, dictionary: [], timeout: .seconds(2)) { _, _ in "Hello." }
        XCTAssertEqual(raw, "um hello")
    }

    func testContextTermsNeedScreenAwareAndNeverReadSecureFields() {
        var recent = DictationVocabulary()
        recent.remember("ping Nadia")
        var reads = 0
        let read: (FocusedField) -> String? = { _ in reads += 1; return "talk to Omar" }
        var focused = field()
        focused.windowTitle = "Roadmap Review"
        XCTAssertEqual(DictationController.contextualStrings(for: focused, dictionary: ["Rick"], screenAware: false, recent: recent, read: read), ["Rick"])
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(DictationController.contextualStrings(for: field(secure: true), dictionary: ["Rick"], screenAware: true, recent: recent, read: read), ["Rick"])
        XCTAssertEqual(reads, 0)
        let terms = DictationController.contextualStrings(for: focused, dictionary: ["Rick"], screenAware: true, recent: recent, read: read)
        XCTAssertEqual(terms.first, "Rick")
        XCTAssertTrue(["Omar", "Roadmap", "Review", "Nadia"].allSatisfy(terms.contains))
    }

    func testSecureFieldsAndSensitiveAppsAreRefused() {
        XCTAssertNotNil(DictationController.refusal(for: nil, sensitive: false))
        XCTAssertNotNil(DictationController.refusal(for: field(secure: true), sensitive: false))
        XCTAssertNotNil(DictationController.refusal(for: field(app: "1Password"), sensitive: true))
        XCTAssertNil(DictationController.refusal(for: field(), sensitive: false))
    }

    func testLandedNeedsAChange() {
        XCTAssertFalse(DictationController.landed("hi", before: "abc", after: "abc"))
        XCTAssertTrue(DictationController.landed("hi", before: "abc", after: "abchi"))
        XCTAssertTrue(DictationController.landed("hi", before: nil, after: "Hi,"))
    }

    func testKeyCodeIsReadOnlyFromKeyEvents() throws {
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertEqual(DictationController.keyCode(of: click), 0)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0x35))
        XCTAssertEqual(DictationController.keyCode(of: key), 0x35)
    }
}
