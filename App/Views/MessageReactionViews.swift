import AppKit
import RChat
import RStore
import SwiftUI

/// The six quick reactions, in the order the tapback capsule shows them.
enum Tapback {
    static let emoji = ["👍", "❤️", "😂", "😮", "😢", "🤔"]

    static func label(_ emoji: String) -> LocalizedStringKey {
        switch emoji {
        case "👍": "Thumbs up"
        case "❤️": "Heart"
        case "😂": "Laughing"
        case "😮": "Surprised"
        case "😢": "Sad"
        case "🤔": "Thinking"
        default: LocalizedStringKey(emoji)
        }
    }
}

/// A reaction on the corner of a bubble. The ring is the panel's own color, so the badge reads as cut out of the bubble it sits on.
struct ReactionBadge: View {
    let emoji: String
    let by: ReactionActor

    var body: some View {
        Text(emoji)
            .font(.rickFootnote)
            .padding(.horizontal, RickSpacing.xs)
            .padding(.vertical, RickSpacing.hair)
            .background(Capsule().fill(Color.rickSolidRaised))
            .padding(RickSize.rule)
            .background(Capsule().fill(Color.rickSolid))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(by == .rick ? Text("Rick reacted \(emoji)") : Text("You reacted \(emoji)"))
    }
}

extension View {
    /// How a reaction badge arrives: it pops in with a bounce, or fades under Reduce Motion.
    func badgePop(reduceMotion: Bool) -> some View {
        transition(reduceMotion ? .opacity : .scale(scale: 0).combined(with: .opacity))
    }
}

/// The glyph buttons that float at a Rick message's trailing edge while the pointer is over it.
struct MessageActionPill: View {
    let rating: MessageRating?
    let reacted: Bool
    let onRate: (MessageRating.Value) -> Void
    let onReact: () -> Void
    let onReply: () -> Void
    let onCopy: () -> Void
    @State private var copied = false
    @ScaledMetric(relativeTo: .footnote) private var side = RickSize.iconAction

    var body: some View {
        HStack(spacing: RickSpacing.xxs) {
            glyph(rating?.value == .up ? "hand.thumbsup.fill" : "hand.thumbsup", "Good response") { onRate(.up) }
            glyph(rating?.value == .down ? "hand.thumbsdown.fill" : "hand.thumbsdown", "Bad response") { onRate(.down) }
            glyph(reacted ? "face.smiling.inverse" : "face.smiling", "React", action: onReact)
            glyph("arrowshape.turn.up.left", "Reply", action: onReply)
            glyph(copied ? "checkmark" : "doc.on.doc", "Copy") { onCopy(); copied = true }
        }
        .padding(RickSpacing.hair)
        .modifier(FloatingSurface())
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private func glyph(_ symbol: String, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.rickGlyph)
                .contentTransition(.symbolEffect(.replace))
                .rickAnimation(RickMotion.micro, value: symbol)
                .frame(width: side, height: side)
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .foregroundStyle(Color.rickTextSecondary)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Six tapback emoji in a capsule. Choosing the one already placed clears it.
struct TapbackCapsule: View {
    let current: String?
    let onPick: (String) -> Void
    @ScaledMetric(relativeTo: .body) private var side = RickSize.minHit

    var body: some View {
        HStack(spacing: RickSpacing.hair) {
            ForEach(Tapback.emoji, id: \.self) { emoji in
                Button { onPick(emoji) } label: {
                    Text(emoji).font(.rickBody)
                        .frame(width: side, height: side)
                        .background { if emoji == current { Circle().fill(Color.rickAccent.opacity(RickOpacity.tint)) } }
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .accessibilityLabel(Tapback.label(emoji))
                .accessibilityAddTraits(emoji == current ? .isSelected : [])
            }
        }
        .padding(RickSpacing.hair)
        .modifier(FloatingSurface())
    }
}

private struct FloatingSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Capsule().fill(Color.rickSolidRaised))
            .overlay(Capsule().strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline))
    }
}

/// The quoted message at the top of a reply bubble. Clicking it takes the transcript to the original.
struct ReplyQuoteHeader: View {
    let quote: ReplyQuote
    let onJump: ((String) -> Void)?

    private var preview: String { QuotePreview.text(quote.text, lines: 3) }

    var body: some View {
        Button { onJump?(quote.id) } label: {
            HStack(spacing: RickSpacing.xs) {
                Capsule().fill(Color.rickOnSystemAccent).frame(width: RickSize.rule)
                VStack(alignment: .leading, spacing: 0) {
                    Text(quote.fromRick ? "Rick" : "You").font(.rickFootnote.weight(.semibold)).foregroundStyle(Color.rickOnSystemAccent)
                    Text(preview).font(.rickFootnote).foregroundStyle(Color.rickOnSystemAccent.opacity(RickOpacity.outline)).lineLimit(3)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: NotchMetrics.readingWidth / 3, alignment: .leading)
            .padding(RickSpacing.xs)
            .background(Color.rickOnSystemAccent.opacity(RickOpacity.wash), in: RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
        }
        .buttonStyle(.rick(.ghost, size: .bare))
        .disabled(onJump == nil)
        .accessibilityLabel(quote.fromRick ? Text("In reply to Rick: \(preview)") : Text("In reply to you: \(preview)"))
        .accessibilityHint("Scrolls to the original message")
    }
}

/// Above the composer while a draft answers one of Rick's messages.
struct ReplyChip: View {
    let message: DisplayMessage
    let onCancel: @MainActor () -> Void

    var body: some View {
        HStack(spacing: RickSpacing.xs) {
            Capsule().fill(Color.rickAccent).frame(width: RickSize.rule)
            VStack(alignment: .leading, spacing: 0) {
                Text("Replying to Rick").font(.rickFootnote.weight(.semibold)).foregroundStyle(Color.rickAccent)
                Text(QuotePreview.text(message.text)).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            RickCloseButton(Text("Cancel reply"), action: onCancel)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, RickSpacing.sm)
        .background(Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Asked once after a thumbs down. Return keeps the words with the rating, the close button keeps the rating alone.
struct RatingReasonField: View {
    let onDone: (String?) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: RickSpacing.xs) {
            TextField("What went wrong?", text: $text, prompt: Text("What went wrong? (optional)"))
                .textFieldStyle(.plain)
                .font(.rickFootnote)
                .focused($focused)
                .onSubmit { onDone(text) }
                .onExitCommand { onDone(nil) }
            RickCloseButton(Text("Skip the reason")) { onDone(nil) }
        }
        .padding(.leading, RickSpacing.sm)
        .background(Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
        .onAppear { focused = true }
    }
}

/// While `active`, a two-finger swipe left on the trackpad calls `action`. It watches scroll events without taking them, so the transcript still scrolls.
struct SwipeLeftProbe: View {
    let active: Bool
    let action: @MainActor () -> Void
    @State private var watch = SwipeWatch()

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: active, initial: true) { _, on in if on { watch.start(action) } else { watch.stop() } }
            .onDisappear { watch.stop() }
    }
}

@MainActor private final class SwipeWatch {
    /// Points of finger travel that count as a swipe, taken from events that run mostly sideways.
    private static let travel: CGFloat = 60
    private var monitor: Any?
    private var travelled: CGFloat = 0
    private var fired = false

    nonisolated init() {}

    func start(_ action: @escaping @MainActor () -> Void) {
        guard monitor == nil else { return }
        (travelled, fired) = (0, false)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.note(event, action) }
            return event
        }
    }

    func stop() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
    }

    private func note(_ event: NSEvent, _ action: @MainActor () -> Void) {
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return }
        if event.phase == .began { (travelled, fired) = (0, false) }
        guard !fired else { return }
        guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { travelled = 0; return }
        // With natural scrolling the deltas already follow the fingers; without it they run the other way.
        travelled += event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        if travelled < -Self.travel { fired = true; action() }
    }
}
