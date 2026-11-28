import RCore
import Testing
@testable import RPhone

struct RemoteApprovalPolicyTests {
    @Test func lowAndMediumRiskMayBeAllowedInPlace() {
        for risk in [Risk.read, .reversibleWrite] { #expect(RemoteApprovalPolicy.way(tool: "notes", summary: "Add a note", truncated: false, risk: risk) == .direct) }
    }

    @Test func highStakesNeedsAFaceAndTheFullHold() {
        for risk in [Risk.externalEffect, .destructive, .system] { #expect(RemoteApprovalPolicy.way(tool: "mail", summary: "Send it", truncated: false, risk: risk) == .faceID) }
        #expect(RemoteApprovalPolicy.holdMs(.faceID) == WorkLimits.holdToAllowMs)
        #expect(RemoteApprovalPolicy.holdMs(.direct) == 0)
    }

    @Test func whatCannotBeReadWholeOrAskedEveryTimeIsNeverAllowedFromABanner() {
        #expect(RemoteApprovalPolicy.way(tool: "notes", summary: "x", truncated: true, risk: .read) == .never)
        #expect(RemoteApprovalPolicy.way(tool: "notes", summary: String(repeating: "x", count: RemoteApprovalPolicy.glanceLimit + 1), truncated: false, risk: .read) == .never)
        #expect(RemoteApprovalPolicy.way(tool: "notes", summary: "a\nb", truncated: false, risk: .read) == .never)
        #expect(RemoteApprovalPolicy.way(tool: "shell", summary: "ls", truncated: false, risk: .read, askEveryTime: true) == .never)
    }

    @Test func theHardlineIsNeverRemote() {
        #expect(RemoteApprovalPolicy.way(tool: "shell", summary: "sudo rm -rf /", truncated: false, risk: .read) == .never)
    }
}
