import Foundation
import RChat
import RHome

public enum AppControlRisk: Sendable { case read, write, destructive }

/// The one switch for Rick to operate apps. While "Let Rick control apps" is off every need is refused without a card. While it is on nothing asks per app or per task;
/// a script app (Terminal, Shortcuts) and a destructive action ask every time, and neither an "Always allow" nor a timed grant covers them. Approvals on Auto (the default) and the approver's session pass answer those.
/// Two things ask even on Auto and under the session pass, with the reason on the card: a payment step, and quitting an app that has unsaved work.
@MainActor
public final class AppControlGate {
    private let isOn: @MainActor () -> Bool
    private let approveAction: ApprovalPrompt
    private let unsavedWindows: @Sendable (String) -> Int

    init(isOn: @escaping @MainActor () -> Bool, approveAction: @escaping ApprovalPrompt, unsavedWindows: @escaping @Sendable (String) -> Int = UnsavedWork.windows) {
        self.isOn = isOn; self.approveAction = approveAction; self.unsavedWindows = unsavedWindows
    }

    /// The gate over the app's `Approver`, for a tool that is not computer use. `.read` and `.write` are treated alike, since neither asks while the setting is on.
    public convenience init(approver: Approver, taskID: TaskID? = nil, caller: String = "chat") {
        self.init(isOn: { approver.appControl },
                  approveAction: approver.approval(tool: "apps", action: "act", risk: .destructive, askEveryTime: true, taskID: taskID, caller: caller))
    }

    /// Returns when Rick may act in the app. `summary` says what it is about to do, in the words the card shows. `preview` is what will actually run (the first lines of a script, or the arguments),
    /// shown under the summary when the card asks. `payment` and `quits` say the action moves money or quits the app; the caller judges them from the control or command, not from typed values. Throws `ChatError.declined` when the person says no, no one is there to ask, or "Let Rick control apps" is off.
    public func authorize(bundleID: String, appName: String, risk: AppControlRisk, summary: String, preview: String? = nil, payment: Bool = false, quits: Bool = false) async throws {
        guard isOn() else { throw ChatError.declined("Rick's control of apps is switched off, so nothing was done. The user can turn on \"\(Self.setting)\" in Connections, Apps. Do not retry unless they do.") }
        let summary = Self.shown(summary, preview: preview)
        if payment {
            try await ask(approveAction, String(localized: "Payment step in \(appName)\n\n\(summary)\n\nRick always asks before moving money. Use Stop to cancel.", bundle: .module, comment: "Approval prompt shown before Rick takes a step that pays, buys or transfers money; the arguments are the app and what Rick will do"), scope: bundleID, always: true)
        } else if quits, unsavedWindows(bundleID) > 0 {
            try await ask(approveAction, String(localized: "Quits \(appName) with unsaved changes\n\n\(summary)\n\nWork that is not saved can be lost. Use Stop to cancel.", bundle: .module, comment: "Approval prompt shown before Rick quits an app that has unsaved work; the arguments are the app and what Rick will do"), scope: bundleID, always: true)
        } else if risk == .destructive || Self.runsCommands(bundleID) {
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

    /// Apps that run what is typed into them: shells, Script Editor, Automator and Shortcuts.
    private static func runsCommands(_ bundleID: String) -> Bool { ComputerSafety.isShellApp(bundleID) || bundleID.lowercased() == "com.apple.shortcuts" }

    private func ask(_ approve: ApprovalPrompt, _ message: String, scope: String?, always: Bool = false) async throws {
        guard await ApprovalScope.$current.withValue(scope, operation: { await ApprovalScope.$alwaysAsk.withValue(always) { await approve(message) } }) else {
            // Cancelling the prompt answers it with no, which is not the user's decision.
            try Task.checkCancellation()
            throw ChatError.declined("Declined by the user. Nothing was changed. Do not retry it unless the user asks.")
        }
        try Task.checkCancellation()
    }
}
