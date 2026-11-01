import ApplicationServices
import Foundation
import Testing
@testable import RChat

@Test func permissionDiagnosticsDistinguishHostHelperMissingFieldsAndChangingIdentity() {
    let identity = ComputerAppIdentity(path: "/fixture/current/Rick.app", bundleID: "com.rick.app", adHoc: true, codeHash: "abc", teamID: "")
    let enabled = JSONValue.object(["structuredContent": .object(["accessibility": .bool(true), "screen_recording": .bool(true)])])
    let disagreement = ComputerDriverDiagnostics.permissionReport(enabled,
        host: ComputerPermissions(accessibility: false, screenRecording: true), identity: identity)
    #expect(disagreement.contains("Driver Accessibility: allowed"))
    #expect(disagreement.contains("Rick process Accessibility: not allowed"))
    #expect(disagreement.contains("disagree") && disagreement.contains(identity.path))
    #expect(disagreement.contains("Ad-hoc signed"))
    let missing = ComputerDriverDiagnostics.permissionReport(.object([:]),
        host: ComputerPermissions(accessibility: true, screenRecording: true), identity: identity)
    #expect(missing.contains("Driver Accessibility: unknown") && missing.contains("Screen Recording: unknown"))
    let stable = ComputerAppIdentity(path: identity.path, bundleID: identity.bundleID, adHoc: false, codeHash: "new hash", teamID: "fixture-team")
    let report = ComputerDriverDiagnostics.permissionReport(enabled,
        host: ComputerPermissions(accessibility: true, screenRecording: true), identity: stable)
    #expect(report.contains("Certificate signed (team fixture-team)"))
    #expect(!report.contains("disagree") && !report.contains("saved entry"))
}

@Test func staleAccessibilityGrantIsReportedAsOff() {
    #expect(ComputerPermissions.accessibilityWorks(trusted: true, probe: { .success }))
    #expect(ComputerPermissions.accessibilityWorks(trusted: true, probe: { .noValue }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: true, probe: { .apiDisabled }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: true, probe: { .cannotComplete }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: false, probe: { Issue.record("An untrusted process must not be probed"); return .success }))
}
