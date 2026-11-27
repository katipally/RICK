@testable import RComputer
import RComputerNative
import AppKit
import XCTest

/// Runs inside the signed Rick app, so the linked driver reports Rick's own grants and identity. A test run never starts Rick's services, so it installs the driver itself.
/// This check never requests permissions, captures pixels, opens a browser, or injects input.
final class ComputerDriverHostTests: XCTestCase {
    func testNativeDriverReportsTheRunningHostWithoutRequestingPermissions() async {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.katipally.rick")
        DriverHost.install(backend: RickComputerNative())
        let result = await ComputerDriverDiagnostics.check()
        print(result)
        XCTAssertTrue(result.hasPrefix("Computer driver runs inside Rick."), result)
    }
}
