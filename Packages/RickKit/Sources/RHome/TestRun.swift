import Foundation

/// Tells code that touches the person's Keychain, permissions or files that XCTest is running it, so it can use a fake.
/// A debug build only: a shipped app has no such switch, and no setting or environment variable can make it ignore its Keychain.
public enum TestRun {
    public static let isActive: Bool = {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil || NSClassFromString("XCTestCase") != nil
        #else
        false
        #endif
    }()

    /// A debug launch with `RICK_ISOLATED=1` leaves the person's login items, Rick Keeper, admin helper, Keychain, Spotlight index and notification permission alone, so it can run beside their real Rick.
    public static let isolated: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["RICK_ISOLATED"] == "1"
        #else
        false
        #endif
    }()
}
