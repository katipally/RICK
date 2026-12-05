import RCore
import RDesign
import RPhone
import SwiftUI

/// How a state reads on screen. The Mac's `BackgroundTasksStrip` uses the same words.
struct StateLook {
    let title: String
    let symbol: String
    let tone: RickTone
}

extension MacTaskView {
    var look: StateLook {
        // A request no Mac claimed is never started once cancelled, so it reads as stopped before an asleep Mac confirms it.
        let state = cancelRequested && self.state == .requested ? .cancelled : self.state
        if cancelRequested, !state.isTerminal { return StateLook(title: String(localized: "Stopping"), symbol: "stop.circle", tone: .neutral) }
        return switch state {
        case .requested, .claimed: StateLook(title: String(localized: "Queued"), symbol: "clock", tone: .neutral)
        case .running: StateLook(title: String(localized: "Working"), symbol: "circle.dotted", tone: .accent)
        case .waiting: StateLook(title: String(localized: "Waiting"), symbol: "clock", tone: .neutral)
        case .needsApproval: StateLook(title: String(localized: "Needs approval"), symbol: "hand.raised.fill", tone: .warning)
        case .needsInput: StateLook(title: String(localized: "Asking you"), symbol: "questionmark.bubble.fill", tone: .warning)
        case .done: StateLook(title: String(localized: "Done"), symbol: "checkmark.circle.fill", tone: .success)
        case .failed where outcome == TaskOutcome.limitReached.rawValue: StateLook(title: String(localized: "Stopped at its limit"), symbol: "exclamationmark.circle", tone: .neutral)
        case .failed: StateLook(title: String(localized: "Failed"), symbol: "exclamationmark.triangle.fill", tone: .error)
        case .cancelled: StateLook(title: String(localized: "Stopped"), symbol: "stop.circle", tone: .neutral)
        }
    }
}

extension ApprovalState {
    var look: StateLook {
        switch self {
        case .allowed: StateLook(title: String(localized: "Allowed"), symbol: "checkmark.circle.fill", tone: .success)
        case .denied: StateLook(title: String(localized: "Denied"), symbol: "xmark.circle.fill", tone: .neutral)
        case .expired: StateLook(title: String(localized: "Expired"), symbol: "clock.badge.xmark", tone: .neutral)
        case .answeredOnMac: StateLook(title: String(localized: "Answered on your Mac"), symbol: "macbook", tone: .neutral)
        case .pending: StateLook(title: String(localized: "Needs your OK"), symbol: "hand.raised.fill", tone: .warning)
        }
    }
}

extension MacStepView {
    var look: (symbol: String, tint: Color, word: String) {
        if kind == .plan { return ("circle.dotted", .rickTextTertiary, String(localized: "Planned")) }
        return switch status {
        case .running: ("circle", .rickAccent, String(localized: "In progress"))
        case .ok: ("checkmark.circle.fill", .rickSuccess, String(localized: "Done"))
        case .failed: ("exclamationmark.circle.fill", .rickError, String(localized: "Failed"))
        case .refused: ("exclamationmark.circle.fill", .rickError, String(localized: "Refused"))
        }
    }

    var elapsed: Text? {
        ms.map { Text(Duration.milliseconds($0), format: Self.durationStyle) }
    }

    private static let durationStyle = Duration.UnitsFormatStyle(allowedUnits: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1))
}
