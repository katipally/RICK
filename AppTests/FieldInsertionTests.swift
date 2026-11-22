@testable import Rick
import ApplicationServices
import AppKit
import XCTest

@MainActor
final class FieldInsertionTests: XCTestCase {
    private struct Scripted: TextInserter {
        let outcome: InsertOutcome
        let log: Log
        let name: String
        func insert(_ text: String, into field: FocusedField) async -> InsertOutcome { log.add(name); return outcome }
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

    private func rungs(_ log: Log, _ outcomes: InsertOutcome...) -> [any TextInserter] {
        outcomes.enumerated().map { Scripted(outcome: $1, log: log, name: ["ax", "paste", "type"][$0]) }
    }

    private func insert(_ rungs: [any TextInserter], before: String? = "abc", verify: Bool = false, shows: [String?] = []) async -> Insertion {
        let reads = Reads(shows)
        return await FieldInsertion.insert("hi", into: field(), before: before, verify: verify, using: rungs, readBack: { reads.next() }, polls: 2, gap: .zero)
    }

    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [String?]
        init(_ values: [String?]) { queue = values }
        func next() -> String? { lock.withLock { queue.isEmpty ? nil : queue.removeFirst() } }
    }

    func testAHardErrorFallsThroughExactlyOnce() async {
        let log = Log()
        let result = await insert(rungs(log, .failed, .handed, .handed))
        XCTAssertEqual(result, .inserted(after: nil))
        XCTAssertEqual(log.all, ["ax", "paste"])
    }

    func testAnInsertionThatWentInNeverRunsAnotherInserter() async {
        let log = Log()
        _ = await insert(rungs(log, .handed, .handed, .handed))
        XCTAssertEqual(log.all, ["ax"])
    }

    func testEveryInserterIsTriedOnlyWhenEveryOneHitsAHardError() async {
        let log = Log()
        let result = await insert(rungs(log, .failed, .failed, .failed))
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(log.all, ["ax", "paste", "type"])
    }

    func testASlowAppThatAppliedTheTextButAnsweredWithAnErrorIsNotPastedInto() async {
        let log = Log()
        let result = await insert(rungs(log, .unsure, .handed, .handed), verify: true, shows: ["abc", "abchi"])
        XCTAssertEqual(result, .inserted(after: "abchi"))
        XCTAssertEqual(log.all, ["ax"], "the field showed the text on the second look, so no paste followed")
    }

    func testAnAmbiguousAnswerWhoseTextNeverShowsFallsThroughToThePaste() async {
        let log = Log()
        let result = await insert(rungs(log, .unsure, .handed), verify: true, shows: ["abc", "abc", "abc", "abchi"])
        XCTAssertEqual(result, .inserted(after: "abchi"))
        XCTAssertEqual(log.all, ["ax", "paste"])
    }

    func testAnAccessibilitySuccessIsVerifiedAndAFieldThatNeverShowsTheTextFallsThrough() async {
        let log = Log()
        let result = await insert(rungs(log, .handed, .handed, .handed), verify: true, shows: ["abc", "abc", "abc", "abc", "abc", "abc"])
        XCTAssertEqual(result, .failed, "a success that left the field unchanged, three times over, is a failure the person is told about")
        XCTAssertEqual(log.all, ["ax", "paste", "type"])
    }

    func testAFieldThatCannotBeReadBackNeverGetsTheTextTwice() async {
        let log = Log()
        let clean = await insert(rungs(log, .handed, .handed), before: nil, verify: false)
        XCTAssertEqual(clean, .inserted(after: nil))
        XCTAssertEqual(log.all, ["ax"])
        let again = Log()
        _ = await insert(rungs(again, .unsure, .handed), before: nil, verify: false)
        XCTAssertEqual(again.all, ["ax"], "with nothing to read back, an error may still have put the text in")
        let slow = Log()
        let stalled = await insert(rungs(slow, .handed, .handed), verify: true, shows: ["abc", nil])
        XCTAssertEqual(stalled, .inserted(after: nil))
        XCTAssertEqual(slow.all, ["ax"], "a read that timed out says nothing, so no paste follows")
    }

    func testAPartialRunIsReportedAsPartialAndNothingTriesToAddTheRest() async {
        let log = Log()
        let result = await insert(rungs(log, .failed, .failed, .partial(landed: 12, total: 40, reason: "The app lost the front")))
        XCTAssertEqual(result, .partial(landed: 12, total: 40, reason: "The app lost the front"))
        let after = Log()
        let first = await insert(rungs(after, .partial(landed: 3, total: 9, reason: nil), .handed))
        XCTAssertEqual(first, .partial(landed: 3, total: 9, reason: nil))
        XCTAssertEqual(after.all, ["ax"])
    }

    func testNativeFieldsTryAccessibilityFirstAndEverythingElsePastes() {
        XCTAssertTrue(FieldInsertion.ladder(native: true).map { "\(type(of: $0))" } == ["AccessibilityInserter", "PasteInserter", "TypingInserter"])
        XCTAssertTrue(FieldInsertion.ladder(native: false).map { "\(type(of: $0))" } == ["PasteInserter", "TypingInserter"])
    }

    func testOnlyANativeTextRoleWithAnElementInsertsThroughAccessibility() {
        XCTAssertFalse(field().insertsNatively)
        var group = field()
        group.element = AXUIElementCreateApplication(1)
        group.role = "AXGroup"
        XCTAssertFalse(group.insertsNatively)
    }

    func testLandedNeedsAChange() {
        XCTAssertFalse(FieldInsertion.landed("hi", before: "abc", after: "abc"))
        XCTAssertTrue(FieldInsertion.landed("hi", before: "abc", after: "abchi"))
        XCTAssertTrue(FieldInsertion.landed("hi", before: nil, after: "Hi,"))
        XCTAssertTrue(FieldInsertion.landed("hello", before: "a ", after: "a hello"))
        XCTAssertFalse(FieldInsertion.landed("hello", before: "abc", after: "ab"))
    }
}
