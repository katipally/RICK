import ApplicationServices
import Foundation
import Testing
import os
@testable import RChat
@testable import RComputer

@Test func driverDiagnosticsReportRicksOwnGrantsAndIdentity() {
    let identity = ComputerAppIdentity(path: "/fixture/current/Rick.app", bundleID: "com.katipally.rick", adHoc: true, codeHash: "abc", teamID: "")
    let healthy = JSONValue.object(["structuredContent": .object(["overall": .string("ok"), "checks": .array([])])])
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
    #expect(unhealthy.hasPrefix("Computer driver check failed"))
    func health(_ overall: String, _ checks: [(String, String)]) -> JSONValue {
        .object(["structuredContent": .object(["overall": .string(overall), "checks": .array(checks.map { .object(["name": .string($0.0), "status": .string("fail"), "message": .string($0.1), "hint": .string("Fix it.")]) })])])
    }
    let degraded = ComputerDriverDiagnostics.report(health: health("degraded", [("tcc_accessibility", "Accessibility is not granted."), ("bundle_identity", "Host bundle differs.")]), permissions: grants(false, true), identity: stable)
    #expect(degraded.hasPrefix("Computer driver runs inside Rick") && degraded.contains("Accessibility: not allowed") && degraded.contains("Driver notes: Host bundle differs.") && !degraded.contains("Driver notes: Accessibility"))
    let failed = ComputerDriverDiagnostics.report(health: health("failed", [("session_active", "No session.")]), permissions: grants(true, true), identity: stable)
    #expect(failed == "Computer driver check failed: No session. Fix it.")
    let elsewhere = JSONValue.object(["structuredContent": .object(["accessibility": .bool(true), "screen_recording": .bool(true), "source": .object(["attribution": .string("caller")])])])
    #expect(ComputerDriverDiagnostics.report(health: healthy, permissions: elsewhere, identity: stable).contains("another app's grants"))
}

@Test func staleAccessibilityGrantIsReportedAsOff() {
    #expect(ComputerPermissions.accessibilityWorks(trusted: true, probe: { .success }))
    #expect(ComputerPermissions.accessibilityWorks(trusted: true, probe: { .noValue }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: true, probe: { .apiDisabled }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: true, probe: { .cannotComplete }))
    #expect(!ComputerPermissions.accessibilityWorks(trusted: false, probe: { Issue.record("An untrusted process must not be probed"); return .success }))
}

/// Records where the probe ran, and lets a test flip the system's trust flag.
private final class ProbeRecord: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (onMain: 0, off: 0, trusted: true, result: AXError.success))
    var onMain: Int { lock.withLock { $0.onMain } }
    var off: Int { lock.withLock { $0.off } }
    var trusted: Bool { get { lock.withLock { $0.trusted } } set { lock.withLock { $0.trusted = newValue } } }
    var result: AXError { get { lock.withLock { $0.result } } set { lock.withLock { $0.result = newValue } } }
    func probed() -> AXError {
        lock.withLock { if Thread.isMainThread { $0.onMain += 1 } else { $0.off += 1 }; return $0.result }
    }
    func cache() -> PermissionCache { PermissionCache(trusted: { self.trusted }, probe: { self.probed() }, screen: { false }, screenGranted: {}, interval: .seconds(60)) }
}

@MainActor @Test func theCachedGrantsNeverProbeAccessibilityOnTheMainThread() async throws {
    let record = ProbeRecord()
    let cache = record.cache()
    #expect(cache.read().accessibility, "a first read answers from the trust flag alone, at once")
    for _ in 0..<50 { _ = cache.read() }
    try await Task.sleep(for: .milliseconds(200))
    #expect(record.onMain == 0, "reading never asks the Dock on the caller's thread, which is the main actor on every key press")
    #expect(record.off == 1, "the one refresh a cold cache asks for ran in the background")
    _ = await cache.refresh()
    #expect(record.onMain == 0 && record.off == 2, "an explicit refresh runs off the main actor too")
}

@Test func aGrantSwitchedOffIsSeenAtOnceAndAStaleOneAfterTheNextProbe() async {
    let record = ProbeRecord()
    let cache = record.cache()
    #expect(await cache.refresh().accessibility)
    record.result = .cannotComplete
    #expect(cache.read().accessibility, "a stale grant is only known once probed again")
    #expect(!(await cache.refresh().accessibility) && !cache.read().accessibility)
    record.trusted = false
    record.result = .success
    #expect(!cache.read().accessibility, "revoked: the live flag says so without a probe")
    _ = await cache.refresh()
    record.trusted = true
    #expect(cache.read().accessibility, "granted again: an older failed probe does not count against the new grant")
}

/// Reading Rick's own signing identity verifies the signature chain, which Security refuses to do on the main thread, and the grant probe waits on the Dock: both must stay callable from a detached task, so a main-actor annotation would not compile.
@Test func theIdentityAndGrantReadsAreNotMainActorIsolated() async {
    let identity = await Task.detached { _ = ComputerPermissions.current; return ComputerAppIdentity.current }.value
    #expect(!identity.path.isEmpty)
}
