import RCore
import RDesign
import RPhone
import SwiftUI

/// What the Mac asked, in the thread. A pending request offers Deny and Review: allowing, and choosing how long, happens in the sheet, after the hold where one is needed.
/// Once answered, expired or taken by the Mac, the same row becomes the resolved card and has no buttons.
struct ApprovalCard: View {
    let approvalID: String
    /// Shown when the request has been pruned from the snapshot.
    let fallback: String
    @Environment(AppModel.self) private var app

    var body: some View {
        if let approval = app.work.snapshot.approvals.first(where: { $0.id == approvalID }) {
            if approval.state == .pending { Pending(approval: approval) } else { ResolvedApprovalCard(approval: approval) }
        } else {
            Text(verbatim: fallback).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private struct Pending: View {
        let approval: ApprovalView
        @Environment(AppModel.self) private var app
        @State private var denying = false
        @State private var failure: String?

        /// The card shows the start of the details. Review shows all of them.
        private static let detailLines = 6

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                band
                VStack(alignment: .leading, spacing: RickSpacing.md) {
                    if let title = approval.taskTitle { Text("Task: \(title)").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
                    Text(verbatim: "\(approval.tool) · \(approval.action)").font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                    details
                    actions
                    SheetFailure(text: failure)
                }
                .padding(RickSpacing.md)
            }
            .background {
                RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous)
                    .fill(Color.rickSurface)
                    .strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline)
            }
            .accessibilityElement(children: .contain)
        }

        private var band: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { ask; Spacer(minLength: RickSpacing.sm); risk }
                VStack(alignment: .leading, spacing: RickSpacing.xxs) { ask; risk }
            }
            .font(.rickCaptionMedium)
            .foregroundStyle(Color.rickWarning)
            .padding(.horizontal, RickSpacing.md)
            .padding(.vertical, RickSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.rickWarning.opacity(RickOpacity.wash), in: UnevenRoundedRectangle(topLeadingRadius: RickRadius.panel, topTrailingRadius: RickRadius.panel, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }

        private var ask: some View { Label(ApprovalState.pending.look.title, systemImage: ApprovalState.pending.look.symbol) }

        @ViewBuilder
        private var risk: some View {
            if approval.requiresHold { Label("High risk", systemImage: RickTone.warning.symbol) }
        }

        /// The Mac's words, unchanged.
        private var details: some View {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(verbatim: approval.summary).font(.rickCaption).foregroundStyle(Color.rickTextPrimary).lineLimit(Self.detailLines)
                if approval.truncated { Text("This request was too long to show in full.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.md)
            .background(Color.rickWell, in: RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
        }

        private var actions: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { deny; review }
                VStack(spacing: RickSpacing.sm) { deny; review }
            }
        }

        private var deny: some View {
            Button {
                denying = true
                Task {
                    await app.work.decide(approval.id, .deny, holdMs: 0)
                    failure = app.work.failure
                    denying = false
                }
            } label: {
                Text("Deny").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(denying)
        }

        private var review: some View {
            Button { app.sheet = .approval(approval.id) } label: {
                Text("Review").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.primary))
        }
    }
}
