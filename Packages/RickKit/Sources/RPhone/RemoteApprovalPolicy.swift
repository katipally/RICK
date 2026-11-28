import Foundation
import RChat
import RCore

/// What a banner button or a Dynamic Island button may do with a Mac approval, the one rule the phone and the Mac's own banners (`TaskNotificationPolicy.mayDecideFromNotification`) both ask.
/// Low and medium risk (a look, or a change Rick can undo) is allowed in place; a high-stakes one needs the person's face and the full hold; anything the Mac's hardline refuses, or a request
/// too long to read in one glance, is never allowed from a banner. Deny is always open. Only allow-once is ever offered here: a broader scope is chosen on the card.
public enum RemoteApprovalPolicy {
    public enum Way: Sendable, Equatable {
        case direct, faceID, never
    }

    /// The longest request a banner or the Island shows whole.
    public static let glanceLimit = 200

    public static func way(for approval: ApprovalView) -> Way {
        way(tool: approval.tool, summary: approval.summary, truncated: approval.truncated, risk: approval.shownRisk ?? approval.risk, askEveryTime: approval.askEveryTime)
    }

    /// `askEveryTime` is the Mac's own flag for what a person must read first (a destructive shell command, a sensitive app); only the Mac knows it.
    public static func way(tool: String, summary: String, truncated: Bool, risk: Risk, askEveryTime: Bool = false) -> Way {
        guard !truncated, !askEveryTime, summary.count <= glanceLimit, !summary.contains(where: \.isNewline), Hardline.violation(tool: tool, text: summary) == nil else { return .never }
        return risk.isHighStakes ? .faceID : .direct
    }

    /// The hold the Mac demands with an allow of this kind: none for a low-risk one, the full hold for one that needed a face.
    public static func holdMs(_ way: Way) -> Int { way == .faceID ? WorkLimits.holdToAllowMs : 0 }
}
