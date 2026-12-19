import RDesign
import SwiftUI

/// A capsule that confirms only once the touch has stayed on it for `duration` seconds. An accent fill sweeps across while it is held and
/// drains if the touch ends early. Assistive technologies confirm with their ordinary activation, which stands in for the hold.
struct HoldToConfirm: View {
    enum Phase { case idle, holding, committed }

    let title: String
    var systemImage: String?
    let duration: Double
    @Binding var phase: Phase
    let committedTitle: String
    let hint: LocalizedStringKey
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress = 0.0

    init(_ title: String, systemImage: String? = nil, duration: Double, phase: Binding<Phase>, committedTitle: String, hint: LocalizedStringKey, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.duration = duration
        _phase = phase
        self.committedTitle = committedTitle
        self.hint = hint
        self.action = action
    }

    var body: some View {
        label(ink: .rickTextPrimary)
            .background(Color.rickSurface)
            .overlay {
                label(ink: .rickOnAccent)
                    .background(Color.rickAccent)
                    .mask(alignment: .leading) { Rectangle().scaleEffect(x: progress, anchor: .leading) }
                    .accessibilityHidden(true)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : RickOpacity.disabled)
            .onLongPressGesture(minimumDuration: duration, perform: commit, onPressingChanged: press)
            .sensoryFeedback(trigger: phase) { _, new in Self.haptic(for: new) }
            .task(id: phase) {
                guard phase == .committed, (try? await Task.sleep(for: .seconds(RickTiming.copiedHold))) != nil else { return }
                phase = .idle
                withAnimation(RickMotion.animation(.release, reduceMotion: reduceMotion)) { progress = 0 }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(phase == .committed ? committedTitle : "")
            .accessibilityHint(hint)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, commit)
    }

    private func label(ink: Color) -> some View {
        HStack(spacing: RickSpacing.sm) {
            if let systemImage { Image(systemName: systemImage) }
            Text(phase == .committed ? committedTitle : title)
        }
        .font(.rickRow)
        .foregroundStyle(ink)
        .multilineTextAlignment(.center)
        .padding(.horizontal, RickSpacing.lg)
        .padding(.vertical, RickSpacing.md)
        .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
    }

    private static func haptic(for phase: Phase) -> SensoryFeedback? {
        switch phase {
        case .idle: nil
        case .holding: RickHaptic.medium
        case .committed: RickHaptic.commit
        }
    }

    private func press(_ down: Bool) {
        if down, phase == .idle {
            phase = .holding
            withAnimation(.linear(duration: max(duration, 0))) { progress = 1 }
        } else if !down, phase == .holding {
            phase = .idle
            withAnimation(RickMotion.animation(.release, reduceMotion: reduceMotion)) { progress = 0 }
        }
    }

    private func commit() {
        guard isEnabled, phase != .committed else { return }
        withAnimation(RickMotion.animation(.success, reduceMotion: reduceMotion)) { progress = 1 }
        phase = .committed
        action()
    }
}
