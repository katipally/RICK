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
}
