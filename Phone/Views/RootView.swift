import RCore
import RLink
import SwiftUI

struct RootView: View {
    let model: PhoneModel

    var body: some View {
        Group {
            if model.mac == nil { PairView(model: model) } else { ChatView(model: model) }
        }
        #if DEBUG
        .overlay(alignment: .top) {
            if let state = Self.preview { LockScreenView(state: state, stale: false).padding().background(.regularMaterial, in: .rect(cornerRadius: 24)).padding() }
        }
        #endif
    }

    #if DEBUG
    /// RICK_ACTIVITY_PREVIEW=ask or run draws the Lock Screen view in the app, since a simulator cannot be locked headlessly.
    private static let preview: RunActivity? = {
        let ask = ApprovalCard(id: "a_preview", taskID: nil, tool: "mail", action: "Send email to Alex Chen?", summary: "", risk: .externalEffect, expiresAt: .now.addingTimeInterval(25))
        switch ProcessInfo.processInfo.environment["RICK_ACTIVITY_PREVIEW"] {
        case "ask": return RunActivity(goals: ["Fill in the Ledger totals", "Sort Downloads"], asks: [ask])
        case "run": return RunActivity(goals: ["Sort Downloads"], asks: [])
        default: return nil
        }
    }()
    #endif
}
