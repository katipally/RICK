import RCore
import SwiftUI

/// A question from Rick that waits for a deliberate answer. The Mac decides when it is stale, so the card counts down to the same moment and then stops taking answers.
struct ApprovalCardView: View {
    let card: ApprovalCard
    let model: PhoneModel
    @State private var answering = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let left = Int(card.expiresAt.timeIntervalSince(timeline.date).rounded(.up))
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) { title; Spacer(); risk }
                    VStack(alignment: .leading, spacing: 6) { title; risk }
                }
                Text(card.action).font(.headline)
                if !card.summary.isEmpty { Text(card.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(8) }
                Text(left > 0 ? "\(left) s left. No answer means Deny." : "Time ran out. Rick treated this as Deny.").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack { buttons(open: left > 0) }
                    VStack { buttons(open: left > 0) }
                }
            }
            .padding(14)
            .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .contain)
        }
    }

    private var title: some View {
        Label("Needs your approval", systemImage: "hand.raised.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
    }

    private var risk: some View {
        Text(card.risk.label).font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 3).background(.orange.opacity(0.18), in: .capsule)
    }

    @ViewBuilder
    private func buttons(open: Bool) -> some View {
        Button("Deny", role: .destructive) { answer(false) }.buttonStyle(.bordered).frame(maxWidth: .infinity).disabled(answering)
        Button("Allow") { answer(true) }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
            .disabled(!open || answering)
    }

    private func answer(_ allow: Bool) {
        answering = true
        Task { await model.answer(card, allow: allow); answering = false }
    }
}

extension Risk {
    var label: String {
        switch self {
        case .read: "Looks only"
        case .reversibleWrite: "Can be undone"
        case .externalEffect: "Reaches others"
        case .destructive: "Cannot be undone"
        case .system: "Changes your Mac"
        }
    }
}
