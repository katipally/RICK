import RDesign
import SwiftUI
import UIKit

/// What a message was as it left the field: its words and where they stood, in screen coordinates.
struct SendFlight: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let from: CGRect
    /// The person's newest message before this one, so the row that did not exist before is the one this lands as.
    let after: String?
    /// How many of the person's messages sent after `after` are other flights' rows, so a second send in quick succession lands as its own row.
    var skipping = 0
}

/// The outline of an outgoing bubble in swift-chat's messages style: a continuous rounded rectangle with a small tail curling off its bottom trailing corner.
private struct BubbleShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
        let reach = radius / 3
        path.move(to: CGPoint(x: rect.maxX - radius * 0.9, y: rect.maxY - radius * 0.6))
        path.addQuadCurve(to: CGPoint(x: rect.maxX + reach, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY - radius * 0.1))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius * 1.1, y: rect.maxY), control: CGPoint(x: rect.maxX - radius * 0.4, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// A sent message's bubble, flying from where the text stood in the field to its place at the foot of the transcript, as swift-chat's own send does.
/// The bubble starts as wide as the field and the words wrap as they did there; it narrows to the width of a bubble while it travels. The real row is hidden from the moment it is drawn until the bubble arrives, and the two swap in a short fade.
/// The landing is read from the transcript every display frame (one shared display link, O(1) to find the row's cell), so a keyboard that moves, a composer that shrinks as it empties or a row that appears late carry the bubble to where the row really is.
/// Under Reduce Motion the bubble fades in at the landing instead of travelling.
struct SendFlightView: View {
    let flight: SendFlight
    let thread: ThreadModel
    let transcript: TranscriptHandle
    /// The composer's height, for where the row will rest before the transcript can say.
    let clearance: CGFloat
    let finish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The bubble's size at its widest, measured from the words, which is where it ends.
    @State private var settled: CGSize?
    @State private var landing: TranscriptScroll.Bridge.Landing?
    @State private var inked = false
    @State private var flying = false
    @State private var arrived = false
    @State private var dissolved = false
    @State private var landings = 0

    /// swift-chat's outgoing bubble.
    private static let radius: CGFloat = 18
    private static let share: CGFloat = 0.75
    /// How far a message's last lines are shown while it flies: the field shows no more.
    private static let lines = 6
    /// How long the real row may take to appear before the bubble gives up waiting for it.
    private static let patience = Duration.seconds(1.5)
    /// How long the words may take to be measured before the flight goes without.
    private static let measuring = Duration.milliseconds(500)

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let size = proxy.size
            ZStack(alignment: .topLeading) {
                measure(cap: min(size.width, ChatTheme.readableWidth) * Self.share)
                bubble(origin: origin, size: size)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .sensoryFeedback(RickHaptic.snap, trigger: landings)
        .task { await run() }
    }

    private var inset: EdgeInsets { EdgeInsets(top: RickSpacing.sm, leading: RickSpacing.md, bottom: RickSpacing.sm, trailing: RickSpacing.md) }

    private func words() -> some View {
        Text(verbatim: flight.text)
            .font(.rickBody)
            .lineLimit(Self.lines)
            .multilineTextAlignment(.leading)
            .padding(inset)
    }

    /// An unseen copy of the bubble at its widest, whose size is where the flight ends.
    private func measure(cap: CGFloat) -> some View {
        words()
            .frame(maxWidth: cap, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { settled = $0 }
    }

    private func bubble(origin: CGPoint, size: CGSize) -> some View {
        let startWidth = flight.from.width + inset.leading + inset.trailing
        let width = flying ? settled?.width ?? startWidth : startWidth
        // Offsets from the container's top leading corner to the bubble's bottom trailing corner.
        let startX = flight.from.maxX + inset.trailing - origin.x
        let startY = flight.from.maxY + inset.bottom - origin.y
        let endX = landing.map { $0.trailing - origin.x - RickSpacing.lg } ?? size.width - RickSpacing.lg
        let endY = landing.map { $0.bottom - origin.y } ?? size.height - clearance - RickSpacing.sm
        return words()
            .foregroundStyle(inked ? Color.rickOnAccent : Color.rickTextPrimary)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(BubbleShape(radius: Self.radius).fill(Color.rickAccent.opacity(inked ? 1 : 0)))
            .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
            .offset(x: (flying ? endX : startX) - size.width, y: (flying ? endY : startY) - size.height)
            .opacity(dissolved || reduceMotion && !arrived ? 0 : 1)
    }

    // MARK: flight

    private func run() async {
        defer { transcript.unconceal(flight.id) }
        let measured = ContinuousClock.now + Self.measuring
        while settled == nil, ContinuousClock.now < measured, !Task.isCancelled { await transcript.nextFrame() }
        track()
        if reduceMotion {
            inked = true
            flying = true
            withAnimation(.easeOut(duration: RickMotion.reducedFade)) { arrived = true }
        } else {
            withAnimation(.easeOut(duration: RickMotion.reducedFade)) { inked = true }
            withAnimation(RickMotion.animation(.morph, reduceMotion: false)) { flying = true }
        }
        let travel = ContinuousClock.now + .seconds(reduceMotion ? RickMotion.reducedFade : RickMotion.Pill.morphSpan)
        while ContinuousClock.now < travel, !Task.isCancelled {
            track()
            await transcript.nextFrame()
        }
        let patience = ContinuousClock.now + Self.patience
        while !track(), ContinuousClock.now < patience, !Task.isCancelled { await transcript.nextFrame() }
        guard !Task.isCancelled else { return }
        landings += 1
        withAnimation(.easeOut(duration: RickMotion.reducedFade)) { dissolved = true }
        transcript.unconceal(flight.id)
        try? await Task.sleep(for: .seconds(RickMotion.reducedFade))
        finish()
    }

    /// Hides the real row as soon as it is drawn and follows the place it rests at. Returns whether the row is drawn.
    @discardableResult
    private func track() -> Bool {
        var later: [String] = []
        for row in thread.rows.reversed() where row.kind == .user {
            if row.id == flight.after { break }
            later.append(row.id)
        }
        let slot = later.count - 1 - flight.skipping
        let mine = slot >= 0 ? later[slot] : nil
        let drawn = transcript.conceal(mine, for: flight.id)
        if let next = transcript.landing(of: mine), landing.map({ abs($0.bottom - next.bottom) > 0.5 || abs($0.trailing - next.trailing) > 0.5 }) ?? true {
            withAnimation(flying && !reduceMotion ? RickMotion.animation(.morph, reduceMotion: false) : nil) { landing = next }
        }
        return drawn
    }
}
