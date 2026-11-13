import Foundation
import RChat
import RHome

public enum AppControlRisk: Sendable { case read, write, destructive }

/// The one switch for Rick to operate apps. While "Let Rick control apps" is off every need is refused without a card. While it is on nothing asks per app or per task;
/// only a sensitive app (`SensitiveAppList`) and a destructive action ask, every time: neither the approval mode nor an "Always allow" or a timed grant covers them. The approver's session pass answers those for the launch.
@MainActor
public final class AppControlGate {
    private let isOn: @MainActor () -> Bool
    private let approveAction: ApprovalPrompt
    private let approveSensitive: ApprovalPrompt
    private let sensitiveIDs: @MainActor @Sendable () -> [String]

    init(isOn: @escaping @MainActor () -> Bool, approveAction: @escaping ApprovalPrompt, approveSensitive: @escaping ApprovalPrompt, sensitiveIDs: @escaping @MainActor @Sendable () -> [String]) {
        self.isOn = isOn; self.approveAction = approveAction; self.approveSensitive = approveSensitive; self.sensitiveIDs = sensitiveIDs
    }

    /// The gate over the app's `Approver`, for a tool that is not computer use. `.read` and `.write` are treated alike, since neither asks while the setting is on.
    public convenience init(approver: Approver, taskID: TaskID? = nil, caller: String = "chat") {
        self.init(isOn: { approver.appControl },
                  approveAction: approver.approval(tool: "apps", action: "act", risk: .destructive, askEveryTime: true, taskID: taskID, caller: caller),
                  approveSensitive: approver.approval(tool: "apps", action: "sensitive", risk: .system, askEveryTime: true, taskID: taskID, caller: caller),
                  sensitiveIDs: { approver.sensitiveApps })
    }

    /// Returns when Rick may act in the app. `summary` says what it is about to do, in the words the card shows. `preview` is what will actually run (the first lines of a script, or the arguments),
    /// shown under the summary when the card asks. Throws `ChatError.declined` when the person says no, no one is there to ask, or "Let Rick control apps" is off.
    public func authorize(bundleID: String, appName: String, risk: AppControlRisk, summary: String, preview: String? = nil) async throws {
        guard isOn() else { throw ChatError.declined("Rick's control of apps is switched off, so nothing was done. The user can turn on \"\(Self.setting)\" in Connections, Apps. Do not retry unless they do.") }
        let summary = Self.shown(summary, preview: preview)
        if isSensitive(bundleID: bundleID, appName: appName) {
            try await askSensitive(appName, summary: summary, scope: bundleID)
        } else if risk == .destructive {
            try await ask(approveAction, summary, scope: bundleID)
        }
    }

    /// One call for a tool that has no gate of its own to keep.
    public static func authorize(bundleID: String, appName: String, risk: AppControlRisk, summary: String, preview: String? = nil, approver: Approver, taskID: TaskID? = nil, caller: String = "chat") async throws {
        try await AppControlGate(approver: approver, taskID: taskID, caller: caller).authorize(bundleID: bundleID, appName: appName, risk: risk, summary: summary, preview: preview)
    }

    static let setting = "Let Rick control apps"
    static let previewLines = 6, previewCharacters = 600

    /// The summary, then the first lines of what will run, so the card shows the action and not only the model's description of it. O(preview).
    static func shown(_ summary: String, preview: String?) -> String {
        let lines = (preview ?? "").split(separator: "\n", omittingEmptySubsequences: true).prefix(previewLines).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return lines.isEmpty ? summary : summary + "\n\n" + String(lines.prefix(previewCharacters))
    }

    var sensitiveList: SensitiveAppList { SensitiveAppList(extra: sensitiveIDs()) }

    func isSensitive(bundleID: String, appName: String) -> Bool { sensitiveList.covers(bundleID: bundleID, name: appName) }

    func askSensitive(_ name: String, summary: String, scope: String) async throws {
        try await ask(approveSensitive, String(localized: "Sensitive app: \(name)\n\n\(summary)\n\nThis can expose passwords, move money or change what Rick may control, so Rick asks every time. Use Stop to cancel.", bundle: .module, comment: "Approval prompt shown before Rick acts in a sensitive app; the second argument says what Rick will do"), scope: scope)
    }

    private func ask(_ approve: ApprovalPrompt, _ message: String, scope: String?) async throws {
        guard await ApprovalScope.$current.withValue(scope, operation: { await approve(message) }) else {
            // Cancelling the prompt answers it with no, which is not the user's decision.
            try Task.checkCancellation()
            throw ChatError.declined("Declined by the user. Nothing was changed. Do not retry it unless the user asks.")
        }
        try Task.checkCancellation()
    }
}
