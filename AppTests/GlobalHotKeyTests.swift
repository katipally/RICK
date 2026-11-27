@testable import Rick
import Carbon.HIToolbox
import RHome
import XCTest

@MainActor
final class GlobalHotKeyTests: XCTestCase {
    /// Combinations no person or app is likely to hold, so registering them in a test host does not collide.
    private let everyModifier = cmdKey | optionKey | controlKey | shiftKey

    func testEachHotKeyRunsOnlyItsOwnActionAndNothingAfterItIsUnregistered() throws {
        var fired: [String] = []
        guard let first = GlobalHotKey(keyCode: kVK_F19, modifiers: everyModifier, action: { fired.append("first") }),
              let second = GlobalHotKey(keyCode: kVK_F18, modifiers: everyModifier, action: { fired.append("second") }) else {
            throw XCTSkip("The system refused a test hot key")
        }
        defer { first.unregister(); second.unregister() }
        XCTAssertNotEqual(first.id, second.id)

        XCTAssertTrue(GlobalHotKey.dispatch(EventHotKeyID(signature: GlobalHotKey.signature, id: second.id)))
        XCTAssertEqual(fired, ["second"])
        XCTAssertTrue(GlobalHotKey.dispatch(EventHotKeyID(signature: GlobalHotKey.signature, id: first.id)))
        XCTAssertEqual(fired, ["second", "first"])

        XCTAssertFalse(GlobalHotKey.dispatch(EventHotKeyID(signature: OSType(0x4F54_4852), id: first.id)), "another signature is not ours")
        first.unregister()
        XCTAssertFalse(GlobalHotKey.dispatch(EventHotKeyID(signature: GlobalHotKey.signature, id: first.id)))
        XCTAssertTrue(GlobalHotKey.dispatch(EventHotKeyID(signature: GlobalHotKey.signature, id: second.id)), "unregistering one leaves the other")
        XCTAssertEqual(fired, ["second", "first", "second"])
    }

    func testAShortcutReadsTheWayMenusWriteIt() {
        XCTAssertEqual(HotKeySetting(keyCode: kVK_Space, modifiers: optionKey, key: "Space").label, "⌥Space")
        XCTAssertEqual(HotKeySetting(keyCode: kVK_ANSI_R, modifiers: cmdKey | shiftKey | controlKey, key: "R").label, "⌃⇧⌘R")
        XCTAssertTrue(HotKeySetting(keyCode: kVK_ANSI_R, modifiers: controlKey, key: "R").hasCommandModifier)
        XCTAssertFalse(HotKeySetting(keyCode: kVK_ANSI_R, modifiers: shiftKey, key: "R").hasCommandModifier, "Shift alone would take a letter from typing")
    }
}
