import RCore
import SwiftUI

/// A question from Rick that waits for a deliberate answer. The Mac decides when it is stale, so the card counts down to the same moment and then stops taking answers.
struct ApprovalCardView: View {
    let card: ApprovalCard
    let model: PhoneModel
    @State private var answering = false
    @State private var armed: Bool
    @State private var voice: VoiceApproval

    init(card: ApprovalCard, model: PhoneModel) {
        self.card = card; self.model = model
        _armed = State(initialValue: !card.risk.isHighStakes)
        _voice = State(initialValue: VoiceApproval(card: card, dictation: Dictation()))
    }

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
                if left > 0 { speaking }
            }
            .padding(14)
            .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .contain)
        }
        .task { if !armed { try? await Task.sleep(for: Risk.armingDelay); armed = true } }
    }

    /// Rick reads the action back, then the person holds the mic and says confirm or deny. Anything unclear is a deny, and the buttons above always work.
    @ViewBuilder private var speaking: some View {
        switch voice.step {
        case .idle:
            Button("Read it to me", systemImage: "speaker.wave.2.fill") { Task { await voice.read() } }.font(.subheadline).disabled(answering)
        case .reading:
            Label("Reading it back…", systemImage: "speaker.wave.2.fill").font(.subheadline).foregroundStyle(.secondary)
        case .ready, .listening:
            Label(voice.step == .listening ? "Listening. Release to answer." : voice.readBack.complete ? "Hold and say confirm or deny" : "Hold and say deny", systemImage: "mic.fill")
                .font(.subheadline.weight(.medium)).padding(10).frame(maxWidth: .infinity)
                .background(voice.step == .listening ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.quaternary), in: .capsule)
                .holdToTalk(begin: voice.hold, end: { cancelled in releaseVoice(cancelled) })
        case .heard(let said): Label("You said: \(said)", systemImage: "checkmark.circle").font(.subheadline).foregroundStyle(.secondary)
        case .denied(let why): Label(why, systemImage: "xmark.circle").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func releaseVoice(_ cancelled: Bool) {
        answering = true
        Task {
            if let allow = await voice.release(cancelled: cancelled) { await model.answer(card, allow: allow) }
            answering = false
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
            .disabled(!open || !armed || answering)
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
