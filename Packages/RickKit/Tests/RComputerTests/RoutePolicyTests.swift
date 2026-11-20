import Foundation
import Testing
@testable import RComputer

@Test func everyGestureTakesRealInputAndAccessibilityActsDoNot() {
    for operation in [ComputerOperation.click, .type, .press_key, .hotkey, .scroll, .drag, .hover] { #expect(RoutePolicy.takesRealInput(operation), "\(operation)") }
    for operation in [ComputerOperation.set_value, .window, .get_window_state, .launch, .wait] { #expect(!RoutePolicy.takesRealInput(operation), "\(operation)") }
    #expect(!RoutePolicy.takesRealInput(.menu) && RoutePolicy.takesRealInput(.menu, hasShortcut: true))
}

@Test @MainActor func anAllowedAppIsNeverAskedOrWaitedForAndAnAskedOneIsAskedOnce() async throws {
    var asked = 0
    let clock = ContinuousClock()
    let took = try await clock.measure { try await RoutePolicy.admit(.always, ask: { asked += 1 }) }
    #expect(asked == 0 && took < .milliseconds(50), "no wait for the user's hands to be still")
    try await RoutePolicy.admit(.ask, ask: { asked += 1 })
    #expect(asked == 1)
}
