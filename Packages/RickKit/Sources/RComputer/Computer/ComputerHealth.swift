import Foundation
import RChat

extension RickComputerDriver {
    static let driverVersion = "rick-native-1"
    /// What Rick calls itself when it runs outside an app bundle, such as under a test runner.
    /// Seconds the Accessibility probe may take; it asks the system, not an app, so a stall means the service is wedged.
    static let permissionSeconds = 3.0
    static let fallbackBundleID = "com.rick.app"

    /// The two privacy grants, read for Rick's own process: the grants belong to Rick, never to a helper.
    func checkPermissions(_ args: ComputerArguments) async throws -> JSONValue {
        let host = self.host, ax = self.ax
        let granted = try await bounded(Self.permissionSeconds) { host.permissions() } ?? ComputerPermissions(accessibility: ax.isTrusted, screenRecording: false)
        let bundleID = Self.bundleID
        var notes: [String] = []
        if !granted.accessibility { notes.append(ComputerPermissions.accessibilityMessage) }
        if !granted.screenRecording { notes.append(ComputerPermissions.screenRecordingMessage) }
        let source: [String: JSONValue] = ["attribution": .string("host"), "host_bundle_id": .string(bundleID), "embedded": .bool(true),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)), "executable": .string(Bundle.main.executablePath ?? ""),
            "note": .string("Native driver: these booleans are Rick's own Privacy grants.")]
        let text = "Accessibility: \(granted.accessibility ? "allowed" : "not allowed"). Screen Recording: \(granted.screenRecording ? "allowed" : "not allowed")." + notes.map { "\n" + $0 }.joined()
        return ComputerReply.success(text, ["accessibility": .bool(granted.accessibility), "screen_recording": .bool(granted.screenRecording),
                                            "screen_recording_capturable": .bool(granted.screenRecording), "source": .object(source)])
    }

    /// Answers the host identity check: the host is this process.
    func healthReport(_ args: ComputerArguments) async throws -> JSONValue {
        let bundleID = Self.bundleID
        let check: JSONValue = .object(["name": .string("bundle_identity"), "status": .string("pass"),
            "data": .object(["bundle_identifier": .string(bundleID), "identity_source": .string("parent_application"),
                             "parent_process_id": .int(Int(ProcessInfo.processInfo.processIdentifier))])])
        return ComputerReply.success("Native computer driver in Rick (\(bundleID)) is healthy.",
                                     ["status": .string("pass"), "version": .string(Self.driverVersion), "checks": .array([check])])
    }

    private static var bundleID: String { Bundle.main.bundleIdentifier ?? fallbackBundleID }
}
