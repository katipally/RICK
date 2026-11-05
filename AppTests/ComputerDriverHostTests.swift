@testable import RComputer
import AppKit
import XCTest

/// Runs inside the signed Rick app, so the native driver reports Rick's own grants and identity.
/// This check never requests permissions, captures pixels, opens a browser, or injects input.
final class ComputerDriverHostTests: XCTestCase {
    func testNativeDriverReportsTheRunningHostWithoutRequestingPermissions() async {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.rick.app")
        let result = await ComputerDriverDiagnostics.check()
        print(result)
        XCTAssertTrue(result.hasPrefix("Computer driver runs inside Rick."), result)
    }
}
