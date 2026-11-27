import RCore
import SwiftUI

/// A button that must be held to press. `pressed` is the action already sent, which disables every button on the card.
struct ButtonPart: View {
    let node: WidgetNode
    let pressed: String?
    let canPress: Bool
    let press: (String) -> Void

    @State private var progress = 0.0
    @State private var confirming = false
    @State private var completions = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let holdSeconds = 1.2
    private var tint: Color { node.tone?.color ?? Color.rickAccent }
    private var title: String { node.text ?? "" }
    private var done: Bool { node.action != nil && pressed == node.action }
    private var enabled: Bool { pressed == nil && canPress }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous)
        return VStack(spacing: RickSpacing.hair) {
            Label(title, systemImage: done ? "checkmark" : "hand.tap").font(Font.rickRow.weight(.semibold))
            if !done { Text(progress > 0 ? "Keep holding" : "Hold to confirm").font(Font.rickFootnote).opacity(RickOpacity.outline) }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(tint)
        .padding(.horizontal, RickSpacing.lg).padding(.vertical, RickSpacing.md)
        .background {
            GeometryReader { proxy in
                shape.fill(tint.opacity(RickOpacity.wash))
                Rectangle().fill(tint.opacity(RickOpacity.edge)).frame(width: proxy.size.width * (done ? 1 : progress)).frame(maxHeight: .infinity)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(tint.opacity(RickOpacity.outline), lineWidth: RickSize.hairline))
        .contentShape(shape)
        .opacity(enabled || done ? 1 : RickOpacity.disabled)
        .onLongPressGesture(minimumDuration: Self.holdSeconds, maximumDistance: 24, perform: complete, onPressingChanged: holding)
        .allowsHitTesting(enabled)
        .focusable(enabled)
        .onKeyPress(keys: [.space, .return]) { _ in confirming = true; return .handled }
        .sensoryFeedback(.success, trigger: completions)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
        .accessibilityHint("Hold to confirm")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if enabled { confirming = true } }
        .confirmationDialog("\(title)?", isPresented: $confirming, titleVisibility: .visible) {
            Button(title, role: node.tone == .error ? .destructive : nil) { complete() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func holding(_ down: Bool) {
        if down { withAnimation(.linear(duration: Self.holdSeconds)) { progress = 1 } }
        else if reduceMotion { progress = 0 }
        else { withAnimation(RickMotion.content) { progress = 0 } }
    }

    private func complete() {
        guard enabled, let action = node.action else { return }
        completions += 1
        press(action)
    }
}
