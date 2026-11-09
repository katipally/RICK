import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

/// The system's seconds since each event type; a type with no entry never happened.
private func clock(_ ago: [CGEventType: Double]) -> (CGEventType) -> Double { { ago[$0] ?? 1_000_000 } }

@Test func aClickOnRicksOwnWindowDoesNotKeepAHandHoldFromLifting() {
    let since = clock([.leftMouseDown: 12, .leftMouseUp: 11.9, .mouseMoved: 30])
    #expect(HandIdle.seconds(since: since, ownClickAge: 12, rickHasKeyboard: false) == 30, "only the hand's own movement counts")
    #expect(HandIdle.seconds(since: since, ownClickAge: nil, rickHasKeyboard: false) == 11.9, "without the own-click record the same click would count")
}

@Test func aClickElsewhereAfterTheOwnClickStillCounts() {
    let since = clock([.leftMouseDown: 2, .leftMouseUp: 1.9, .mouseMoved: 30])
    #expect(HandIdle.seconds(since: since, ownClickAge: 12, rickHasKeyboard: false) == 1.9)
}

@Test func keysTypedInRicksOwnWindowDoNotCountButOtherInputDoes() {
    let since = clock([.keyDown: 3, .scrollWheel: 9])
    #expect(HandIdle.seconds(since: since, ownClickAge: nil, rickHasKeyboard: true) == 9)
    #expect(HandIdle.seconds(since: since, ownClickAge: nil, rickHasKeyboard: false) == 3)
}

@Test func theHoldLiftsOnceOnlyRicksOwnInputIsLeft() {
    let since = clock([.leftMouseDown: 1, .leftMouseUp: 0.9, .keyDown: 1])
    #expect(HandIdle.seconds(since: since, ownClickAge: 1, rickHasKeyboard: true) >= TaskControl.handQuiet)
}
