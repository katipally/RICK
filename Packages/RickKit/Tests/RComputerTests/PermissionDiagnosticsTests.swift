import ApplicationServices
import Foundation
import Testing
@testable import RChat
@testable import RComputer

@Test func driverDiagnosticsReportRicksOwnGrantsAndIdentity() {
    let identity = ComputerAppIdentity(path: "/fixture/current/Rick.app", bundleID: "com.rick.app", adHoc: true, codeHash: "abc", teamID: "")
    let healthy = JSONValue.object(["structuredContent": .object(["status": .string("pass")])])
    func grants(_ ax: Bool, _ capture: Bool) -> JSONValue {
        .object(["structuredContent": .object(["accessibility": .bool(ax), "screen_recording": .bool(capture)])])
    }
    let missing = ComputerDriverDiagnostics.report(health: healthy, permissions: grants(false, true), identity: identity)
    #expect(missing.contains("Accessibility: not allowed") && missing.contains("Screen Recording: allowed"))
    #expect(missing.contains(identity.path) && missing.contains("Ad-hoc signed") && missing.contains("Grant the missing access"))
    let unknown = ComputerDriverDiagnostics.report(health: healthy, permissions: .object([:]), identity: identity)
    #expect(unknown.contains("Accessibility: not allowed") && unknown.contains("Screen Recording: not allowed"))
    let stable = ComputerAppIdentity(path: identity.path, bundleID: identity.bundleID, adHoc: false, codeHash: "new hash", teamID: "fixture-team")
    let report = ComputerDriverDiagnostics.report(health: healthy, permissions: grants(true, true), identity: stable)
    #expect(report.contains("Certificate signed (team fixture-team)") && !report.contains("Grant the missing access"))
    let unhealthy = ComputerDriverDiagnostics.report(health: .object([:]), permissions: grants(true, true), identity: stable)
    #expect(unhealthy.contains("failed"))
}

@Test func staleAccessibilityGrantIsReportedAsOff() {
    #expect(ComputerPermissions.accessibilityWorks(trusted: true, probe: { .success }))
    #expect(ComputerPermissions.accessibilityWorks(trusted: true, probe: { .noValue }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: true, probe: { .apiDisabled }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: true, probe: { .cannotComplete }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: false, probe: { Issue.record("An untrusted process must not be probed"); return .success }))
}
