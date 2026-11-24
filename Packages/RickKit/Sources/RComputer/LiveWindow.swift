import AppKit
import Foundation
import RChat

/// One still of the window a delegated task is working in, for the inbox's live view.
public enum LiveWindow {
    public struct Shot: Sendable {
        public let png: Data
        public let appName: String?
    }

    /// Longest side of a live still. The view is a glance, so it costs far less than the model's own screenshots.
    public static let defaultMaxEdge = 960

    /// Apart from the model's turns (`rick-` plus a task or turn id), so a look here never replaces what a turn has read.
    private static let session = "rick-live"

    /// Looks through the driver, display only, so the window's own pixels come back whatever covers it and no snapshot or action capture a task holds is replaced. A password manager,
    /// a sign-in screen or a privacy pane is refused before the driver is asked. Needs Screen Recording. Throws a short, readable reason otherwise, or when the window has closed.
    /// Nil while the driver is busy with a model's call: the view keeps its last still instead of queuing a look behind the call.
    public static func shot(of target: TaskControl.Target, maxEdge: Int = defaultMaxEdge, host: DriverHost = .shared) async throws -> Shot? {
        guard await !host.isBusy else { return nil }
        guard CGPreflightScreenCaptureAccess() else { throw SoftFailure(ComputerPermissions.screenRecordingMessage) }
        let app = NSRunningApplication(processIdentifier: target.pid)
        guard let window = WindowCatalog.window(id: target.windowID) else { throw SoftFailure("The window has closed.") }
        if let reason = refusal(pid: target.pid, ownPID: ProcessInfo.processInfo.processIdentifier, bundleID: app?.bundleIdentifier ?? "", name: window.appName, title: window.title.isEmpty ? nil : window.title) {
            throw SoftFailure(reason)
        }
        let result = try await host.call(name: "get_window_state", arguments: .object([
            "pid": .number(Double(target.pid)), "window_id": .number(Double(target.windowID)), "include_accessibility_tree": .bool(false),
            "display_only": .bool(true), "max_dimension": .number(Double(maxEdge)), "screenshot_format": .string("png"), "session": .string(session)
        ]))
        return Shot(png: try png(in: result), appName: app?.localizedName)
    }

    static func refusal(pid: pid_t, ownPID: pid_t, bundleID: String, name: String, title: String?) -> String? {
        if pid == ownPID { return "Rick does not capture its own windows." }
        guard !SensitiveApps.covers(bundleID: bundleID, name: name), !SensitiveApps.hidesWindow(bundleID: bundleID, title: title) else {
            return "Rick does not capture sensitive apps such as password managers, banks or the sign-in screen."
        }
        return nil
    }

    static func png(in result: JSONValue) throws -> Data {
        let content = result["content"]?.array ?? []
        if let data = content.lazy.compactMap({ $0["type"]?.string == "image" ? $0["data"]?.string : nil }).first.flatMap({ Data(base64Encoded: $0) }) { return data }
        let said = content.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }.joined(separator: " ")
        throw SoftFailure(said.isEmpty ? "The window could not be captured; it may have closed, moved or gone to sleep." : said)
    }
}
