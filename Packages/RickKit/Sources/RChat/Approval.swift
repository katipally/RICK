import Foundation
import RHome

public struct ApprovalRequest: Sendable, Equatable {
    /// `.high` actions can never be remembered, whatever settings.json says.
    public enum Risk: Sendable, Equatable { case standard, high }
    public var tool: String
    public var action: String
    public var summary: String
    public var risk: Risk
    /// Narrows a remembered answer, for example to one website. Nil remembers the action everywhere.
    public var scope: String?
    public var key: String { "\(tool).\(action)" + (scope.map { "@" + $0 } ?? "") }
    public var canRemember: Bool { risk == .standard }

    public init(tool: String, action: String, summary: String, risk: Risk = .standard, scope: String? = nil) {
        self.tool = tool; self.action = action; self.summary = summary; self.risk = risk; self.scope = scope
    }
}

public enum ApprovalDecision: Sendable, Equatable { case allowOnce, alwaysAllow, deny }

/// Shows a request and returns the user's answer. The app supplies one; swap it to change how approvals look.
public protocol ApprovalPresenter: Sendable {
    @MainActor func present(_ request: ApprovalRequest) async -> ApprovalDecision
}

/// The single gate for every action that changes data or has side effects.
@MainActor
public final class Approver {
    private let settings: ConfigFile<RickSettings>
    private let presenter: any ApprovalPresenter

    public init(settings: ConfigFile<RickSettings>, presenter: any ApprovalPresenter) {
        self.settings = settings; self.presenter = presenter
    }

    /// Returns when the action may run; throws `ChatError.declined` otherwise.
    public func authorize(_ request: ApprovalRequest) async throws {
        try Task.checkCancellation()
        if request.canRemember, settings.value.alwaysAllow.contains(request.key) { return }
        let decision = await presenter.present(request)
        try Task.checkCancellation()
        switch decision {
        case .allowOnce: return
        case .alwaysAllow:
            guard request.canRemember else { return }
            do { try settings.update { if !$0.alwaysAllow.contains(request.key) { $0.alwaysAllow.append(request.key) } } }
            catch { RickLog.error("Could not save always-allow for \(request.key): \(error.localizedDescription)") }
        case .deny: throw ChatError.declined("Declined by the user. Nothing was changed. Do not retry unless asked.")
        }
    }

    /// Adapts a tool that still asks with a plain summary and a yes/no answer.
    public func approval(tool: String, action: String, risk: ApprovalRequest.Risk) -> ComputerUseSession.Approval {
        { [self] summary in
            (try? await authorize(ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk))) != nil
        }
    }
}
