import Foundation
import Testing
@testable import RComputer

@Test func routePolicyDecidesFromPermissionIdleTimeAndWhoStartedIt() {
    let busy = 0.5, quiet = RoutePolicy.idleNeeded
    let table: [(RoutePolicy.Permission, TimeInterval, Bool, RoutePolicy.Decision)] = [
        (.ask, busy, false, .ask), (.ask, quiet, false, .ask),
        (.always, busy, false, .wait), (.always, quiet - 0.01, false, .wait), (.always, quiet, false, .proceed), (.always, .infinity, false, .proceed),
        (.ask, busy, true, .proceed), (.always, busy, true, .proceed)
    ]
    for (permission, idle, user, expected) in table {
        #expect(RoutePolicy.decide(permission, idle: idle, userInitiated: user) == expected, "\(permission) idle=\(idle) user=\(user)")
    }
}

@Test @MainActor func routePolicyGateWaitsForQuietAndAsksOnce() async throws {
    var reads = 0
    try await RoutePolicy.gate({ .always }, idle: { reads += 1; return reads < 3 ? 0 : 10 }, poll: .milliseconds(1))
    #expect(reads == 3)

    var asked = 0
    try await RoutePolicy.gate({ .ask }, idle: { 0 }, ask: { asked += 1 })
    #expect(asked == 1)

    try await RoutePolicy.gate({ .ask }, userInitiated: true, idle: { 0 }, ask: { asked += 1 })
    #expect(asked == 1)

    let waiting = Task { @MainActor in try await RoutePolicy.gate({ .always }, idle: { 0 }, poll: .milliseconds(5)) }
    try await Task.sleep(for: .milliseconds(30))
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
}
