import RCore
import SwiftUI

/// One card at a time. Tap or press space to flip, the buttons or arrow keys to move. No swipes, so the chat still scrolls.
struct FlashcardsPart: View {
    let node: WidgetNode
    @State private var index = 0
    @State private var flipped = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric private var minHeight = 120.0

    private var cards: [WidgetNode.Item] { node.items ?? [] }
    private var current: Int { min(index, max(0, cards.count - 1)) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            if let card = cards.indices.contains(current) ? cards[current] : nil {
                face(card)
                controls
            } else {
                Text("No cards").font(Font.rickRow).foregroundStyle(Color.rickTextSecondary)
            }
        }
        .rickCard(.tile)
        .focusable()
        .onKeyPress(.space) { flip(); return .handled }
        .onKeyPress(.leftArrow) { move(-1); return .handled }
        .onKeyPress(.rightArrow) { move(1); return .handled }
    }

    @ViewBuilder private func face(_ card: WidgetNode.Item) -> some View {
        let front = side(card.title, hint: "Front"), back = side(card.detail ?? "", hint: "Back")
        Group {
            if reduceMotion {
                ZStack { front.opacity(flipped ? 0 : 1); back.opacity(flipped ? 1 : 0) }
                    .animation(.easeInOut(duration: 0.2), value: flipped)
            } else {
                Flip(angle: flipped ? 180 : 0, front: front, back: back)
                    .animation(.smooth(duration: 0.45), value: flipped)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: flip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Card \(current + 1) of \(cards.count), \(flipped ? "back" : "front")")
        .accessibilityValue(flipped ? card.detail ?? "" : card.title)
        .accessibilityHint("Flips the card")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Flip", flip)
    }

    private func side(_ text: String, hint: String) -> some View {
        ScrollView(.vertical) {
            Text(text).font(.title3.weight(.medium)).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.center)
                .minimumScaleFactor(0.7).frame(maxWidth: .infinity, minHeight: minHeight - 2 * RickSpacing.md).padding(RickSpacing.md)
                .overlay(alignment: .topTrailing) { Text(hint).font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary).padding(RickSpacing.xxs) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 280)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickAccent.opacity(0.1)).strokeBorder(Color.rickStroke, lineWidth: 1))
    }

    private var controls: some View {
        HStack {
            Button { move(-1) } label: { Image(systemName: "chevron.left") }.disabled(current == 0).accessibilityLabel("Previous card")
            Spacer(minLength: RickSpacing.sm)
            Text("\(current + 1) of \(cards.count)").font(Font.rickCaption.monospacedDigit()).foregroundStyle(Color.rickTextSecondary)
            Spacer(minLength: RickSpacing.sm)
            Button { move(1) } label: { Image(systemName: "chevron.right") }.disabled(current >= cards.count - 1).accessibilityLabel("Next card")
        }
        .buttonStyle(.bordered)
    }

    private func flip() { flipped.toggle() }

    private func move(_ step: Int) {
        let next = current + step
        guard cards.indices.contains(next) else { return }
        flipped = false
        index = next
    }
}

/// Turns about the vertical axis and swaps faces at the edge-on moment, which only an animatable angle can find.
private struct Flip<Front: View, Back: View>: View, @preconcurrency Animatable {
    var angle: Double
    let front: Front, back: Back

    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    var body: some View {
        ZStack {
            front.opacity(angle < 90 ? 1 : 0)
            back.rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0)).opacity(angle < 90 ? 0 : 1)
        }
        .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
    }
}
