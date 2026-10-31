@testable import RChat
import AppKit
import XCTest

/// Runs inside the signed Rick app, so the real helper must observe Rick's actual host identity.
/// This check never requests permissions, captures pixels, opens a browser, or injects input.
final class ComputerDriverHostTests: XCTestCase {
    func testBundledDriverVerifiesTheRunningHostWithoutRequestingPermissions() async {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.rick.app")
        let result = await ComputerDriverDiagnostics.check()
        print(result)
        XCTAssertTrue(result.hasPrefix("Background driver 0.38.0 verified; permissions belong to Rick."), result)
    }

    @MainActor func testBackgroundControlAgainstDisposableFixture() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RICK_RUN_BACKGROUND_FIXTURE_TESTS"] == "1", "Opt-in background desktop task; off by default.")
        let permissions = ComputerPermissions.current
        try XCTSkipUnless(permissions.accessibility && permissions.screenRecording, "Grant Rick Accessibility and Screen Recording first; this test never requests them.")
        let fixtureID = "com.rick.desktop-fixture"
        let sentinelID = "com.rick.focus-fixture"
        try XCTSkipUnless(NSRunningApplication.runningApplications(withBundleIdentifier: fixtureID).isEmpty, "A fixture is already running; do not disturb it.")
        try XCTSkipUnless(NSRunningApplication.runningApplications(withBundleIdentifier: sentinelID).isEmpty, "A focus fixture is already running; do not disturb it.")
        let fixtureURL = URL(fileURLWithPath: "/tmp/RickDesktopFixture.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: fixtureURL.path), "Run scripts/prepare-desktop-fixture.sh first.")
        let prior = NSWorkspace.shared.frontmostApplication
        try XCTSkipIf(prior?.bundleIdentifier == "com.apple.UserNotificationCenter", "A system notice is foreground; finish that interaction before background acceptance.")
        let fixture = try await NSWorkspace.shared.openApplication(at: fixtureURL, configuration: .init())
        var sentinel: NSRunningApplication?
        defer { fixture.terminate(); sentinel?.terminate(); prior?.activate() }
        try await Task.sleep(for: .milliseconds(300))
        prior?.activate()
        try await Task.sleep(for: .milliseconds(200))
        let package = try XCTUnwrap(CUADriverPackage.bundled())
        let client = EmbeddedCUADriver(package: package)
        let driver = CUADesktopDriver(client: client)
        defer { driver.finish() }
        let began = ContinuousClock.now
        let runID = UUID().uuidString
        let readyDeadline = ContinuousClock.now + .seconds(5)
        var windows: [DesktopWindow] = []
        repeat {
            windows = try await driver.windows(bundleID: fixtureID)
            if windows.contains(where: { $0.pid == fixture.processIdentifier }) { break }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < readyDeadline
        if windows.isEmpty {
            let scoped = try await client.call("list_windows", ["pid": .number(Double(fixture.processIdentifier)), "on_screen_only": .bool(true)])
            print("Fixture-only PID window diagnostic: \(scoped["structuredContent"]?.json ?? "missing")")
            let allSpaces = try await client.call("list_windows", ["pid": .number(Double(fixture.processIdentifier)), "on_screen_only": .bool(false)])
            print("Fixture-only all-Spaces diagnostic: \(allSpaces["structuredContent"]?.json ?? "missing")")
            print("Fixture app identity: pid=\(fixture.processIdentifier), bundle=\(fixture.bundleIdentifier ?? "unknown"), active=\(fixture.isActive), terminated=\(fixture.isTerminated)")
        }
        let window = try XCTUnwrap(windows.first { $0.pid == fixture.processIdentifier }, "The newly launched fixture did not publish a visible window within five seconds.")
        var observation = try await driver.observe(window, fullDisplay: false, maxPixels: 1_000_000)
        // First-use capture notices and host startup happen before the measured
        // input phase. Never dismiss a notice or measure the target as foreground.
        try XCTSkipIf(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.UserNotificationCenter", "A system notice interrupted capture setup; review it before acceptance.")
        let focusApp = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/tmp/RickFocusFixture.app"), configuration: .init())
        sentinel = focusApp
        for _ in 0..<30 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == focusApp.processIdentifier { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let foreground = try XCTUnwrap(NSWorkspace.shared.frontmostApplication?.processIdentifier)
        let pointer = try XCTUnwrap(CGEvent(source: nil)?.location)
        guard foreground == focusApp.processIdentifier, foreground != fixture.processIdentifier else {
            XCTFail("The disposable focus sentinel must be foreground before testing background input.")
            return
        }
        func input(_ operation: DesktopOperation, label: String, text: String = "") throws -> DesktopArguments {
            let element = try XCTUnwrap(observation.elements.first { $0.label == label })
            return DesktopArguments(operation: operation, bundleID: fixtureID, windowID: window.id,
                x: Int((element.frame.midX - observation.captureFrame.minX) * CGFloat(observation.image.width) / observation.captureFrame.width),
                y: Int((element.frame.midY - observation.captureFrame.minY) * CGFloat(observation.image.height) / observation.captureFrame.height), text: text)
        }
        try await driver.perform(input(.typeText, label: "Fixture input", text: "Background Rick verified"), observation: observation)
        observation = try await driver.observe(window, fullDisplay: false, maxPixels: 1_000_000)
        try await driver.perform(input(.click, label: "Apply fixture"), observation: observation)
        try await Task.sleep(for: .milliseconds(200))
        let state = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: "/tmp/rick-desktop-fixture-state.json")))
        XCTAssertEqual(state["text"], .string("Background Rick verified"))
        XCTAssertEqual(state["clicks"], .number(1))
        XCTAssertEqual(state["pid"], .number(Double(fixture.processIdentifier)))
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foreground)
        XCTAssertEqual(CGEvent(source: nil)?.location, pointer)
        if let path = ProcessInfo.processInfo.environment["RICK_BACKGROUND_EVALUATION_OUT"], !path.isEmpty {
            let elapsed = ContinuousClock.now - began
            let passed = state["text"] == .string("Background Rick verified") && state["clicks"] == .number(1)
                && state["pid"] == .number(Double(fixture.processIdentifier))
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground && CGEvent(source: nil)?.location == pointer
            let identity = ComputerAppIdentity.current
            let result: JSONValue = .object(["status": .string(passed ? "passed" : "failed"), "run_id": .string(runID), "finished_at": .string(Date.now.formatted(.iso8601)),
                "host_bundle_id": .string(identity.bundleID), "host_code_hash": .string(identity.codeHash), "host_path": .string(identity.path),
                "foreground_before_pid": .number(Double(foreground)), "foreground_after_pid": .number(Double(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)),
                "target_pid": .number(Double(fixture.processIdentifier)), "focus_sentinel_pid": .number(Double(focusApp.processIdentifier)),
                "state_pid": state["pid"] ?? .null,
                "task": .string("fixture-type-and-apply"), "driver": .string("0.38.0"),
                "text_matches": .bool(state["text"] == .string("Background Rick verified")), "clicks": state["clicks"] ?? .null,
                "foreground_preserved": .bool(NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground),
                "pointer_preserved": .bool(CGEvent(source: nil)?.location == pointer),
                "seconds": .number(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)])
            let file = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(result).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}
