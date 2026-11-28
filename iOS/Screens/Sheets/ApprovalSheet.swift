import RCore
import RDesign
import RPhone
import SwiftUI
import UIKit

/// One request in full: what is asked, where, the Mac's exact words, and the two answers the phone can give, allow this once or deny.
/// Once the request is answered, expired or taken by the Mac, the same sheet is the record, with no actions.
struct ApprovalSheet: View {
    let approvalID: String
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The last copy the snapshot held, for a request pruned while the sheet is open.
    @State private var seen: ApprovalView?
    /// What this phone answered, until the Mac's own record catches up.
    @State private var answered: ApprovalView?
    @State private var phase = HoldToConfirm.Phase.idle
    @State private var holdStart: Date?
    @State private var sending = false
    @State private var failure: String?
    @State private var openedAt = Date.now

    private static let arming = Risk.armingDelay / .seconds(1)
    /// The measured hold starts a frame after the control's own clock, so the control is asked for a little more than the Mac requires.
    private static let holdMargin = 0.1

    private var live: ApprovalView? { app.work.snapshot.approvals.first { $0.id == approvalID } }

    private var approval: ApprovalView? {
        guard let live else { return answered ?? seen }
        return live.state == .pending ? answered ?? live : live
    }

    var body: some View {
        Group {
            if let approval, approval.state == .pending {
                RickSheet("Needs your OK") { details(approval) } actions: { actions(approval) }
            } else if let approval {
                RickSheet("Request") { details(approval) }
            } else {
                RickSheet("Request") {
                    Text("This request is no longer available.").font(.rickBody).foregroundStyle(Color.rickTextSecondary)
                }
            }
        }
        .onChange(of: live, initial: true) { _, new in if let new { seen = new } }
        .liveWhilePresented(approval?.state == .pending, work: app.work)
    }

    private func details(_ approval: ApprovalView) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if approval.state != .pending { outcome(approval) }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(verbatim: "\(approval.tool) · \(approval.action)").font(.rickTitle).foregroundStyle(Color.rickTextPrimary)
                Text("Asked on \(approval.deviceName)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                if let title = approval.taskTitle { Text("Task: \(title)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                if approval.requiresHold {
                    Label("High risk", systemImage: RickTone.warning.symbol)
                        .font(.rickCaptionMedium)
                        .foregroundStyle(Color.rickWarning)
                        .padding(.horizontal, RickSpacing.md)
                        .padding(.vertical, RickSpacing.xs)
                        .background(Color.rickWarning.opacity(RickOpacity.wash), in: Capsule())
                }
            }
            well(approval).accessibilitySortPriority(1)
            if approval.state == .pending { scope(approval) }
        }
        .accessibilityElement(children: .contain)
    }

    private func well(_ approval: ApprovalView) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("Exact details").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary)
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if approval.summary.isEmpty {
                    Text("The Mac sent no details.").foregroundStyle(Color.rickTextSecondary)
                } else {
                    Text(verbatim: approval.summary).foregroundStyle(Color.rickTextPrimary).textSelection(.enabled)
                }
                if approval.truncated { Text("This request was too long to show in full.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
            .font(.rickBody)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.md)
            .background(Color.rickWell, in: RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
        }
    }

    private func scope(_ approval: ApprovalView) -> some View {
        Label {
            if approval.truncated {
                Text("It is too long to review here, so you can only deny it. You can approve it on your Mac.")
            } else {
                Text("Allowing from your \(UIDevice.current.localizedModel) covers this one action only. Rick asks again next time.")
            }
        } icon: {
            Image(systemName: "info.circle")
        }
        .font(.rickFootnote)
        .foregroundStyle(Color.rickTextSecondary)
    }

    private func outcome(_ approval: ApprovalView) -> some View {
        let look = approval.state.look
        let when = approval.decidedAt ?? (approval.state == .expired ? approval.expiresAt : approval.createdAt)
        return HStack(spacing: RickSpacing.md) {
            Image(systemName: look.symbol).font(.rickIcon).foregroundStyle(look.tone.color)
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(verbatim: look.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                Text(verbatim: "\(approval.decidedBy ?? approval.deviceName), \(when.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
                if approval.state == .expired { Text("Nobody answered in time, so it was not allowed.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
            }
        }
        .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
        .accessibilityElement(children: .combine)
    }

    // MARK: answering

    @ViewBuilder
    private func actions(_ approval: ApprovalView) -> some View {
        VStack(spacing: RickSpacing.sm) {
            SheetFailure(text: failure)
            if approval.truncated {
                deny
            } else if approval.requiresHold {
                hold
                deny
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.sm) { deny; allow }
                    VStack(spacing: RickSpacing.sm) { allow; deny }
                }
            }
        }
    }

    /// The control completes only after a full hold, and VoiceOver's activation completes it directly: that deliberate, labelled activation stands in for the hold.
    private var hold: some View {
        HoldToConfirm(String(localized: "Hold to allow once"), systemImage: "checkmark", duration: holdSeconds, phase: $phase, committedTitle: String(localized: "Allowed once"), hint: "Touch and hold to allow this once. With VoiceOver, double tap.") {
            let held = holdStart.map { Int(Date.now.timeIntervalSince($0) * 1000) }
            holdStart = nil
            send(allow: true, holdMs: held ?? WorkLimits.holdToAllowMs)
        }
        .onChange(of: phase) { _, new in
            if new == .holding { holdStart = .now } else if new != .committed { holdStart = nil }
        }
    }

    /// Reduce Motion halves the control's hold, but the Mac wants the full time whatever the motion setting.
    private var holdSeconds: Double { (Double(WorkLimits.holdToAllowMs) / 1000 + Self.holdMargin) * (reduceMotion ? 2 : 1) }

    private var allow: some View {
        Button {
            guard Date.now.timeIntervalSince(openedAt) >= Self.arming else { return }
            send(allow: true, holdMs: 0)
        } label: {
            Text("Allow once").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.primary))
        .disabled(sending)
    }

    private var deny: some View {
        Button { send(allow: false, holdMs: 0) } label: {
            Text("Deny").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.secondary))
        .disabled(sending)
    }

    private func send(allow: Bool, holdMs: Int) {
        guard !sending, let asked = approval else { return }
        sending = true
        Task {
            await app.work.decide(asked.id, allow: allow, holdMs: holdMs)
            failure = app.work.failure
            if failure == nil {
                var decided = asked
                decided.state = allow ? .allowed : .denied
                decided.decidedBy = String(localized: "This \(UIDevice.current.localizedModel)")
                decided.decidedAt = .now
                answered = decided
            }
            sending = false
        }
    }
}
