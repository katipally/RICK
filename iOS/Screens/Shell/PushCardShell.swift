import RDesign
import SwiftUI
import UIKit

/// The narrow layout: the page stack is a card that slides aside to show the chat list beneath it (toward the trailing side) or Rick's panel (toward the leading side).
/// The card follows the finger one to one in both directions, gives past its travel, and settles with a spring that never overshoots.
/// Under Reduce Motion nothing slides: the panel fades in over the card.
struct PushCardShell<Card: View>: View {
    private typealias Side = AppModel.Side
    private typealias Push = RickMotion.PushCard

    /// A pan in progress. `translation` is the finger's physical x travel since it began; `opened` is whether the card was already at full travel.
    private struct Drag {
        let side: Side
        let opened: Bool
        var translation: CGFloat = 0
    }

    @Environment(AppModel.self) private var app
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var dragging: Drag?
    @State private var mounted: Set<Side> = []
    /// The side opened most recently, which stays drawn while the card slides back over it and is the only one drawn once it is closed.
    @State private var last: Side?
    @State private var width: CGFloat = 0
    @State private var insets = EdgeInsets()
    @ScaledMetric(relativeTo: .body) private var measure = Push.measure
    private let card: Card

    init(@ViewBuilder card: () -> Card) { self.card = card() }

    /// The panel's share of the width, or, when that is narrower than the text needs at this text size, all of it but the card's edge.
    private var reveal: CGFloat {
        let share = min(width * Push.reveal, RickSize.sheetMax)
        return share >= measure ? share : max(share, width - RickSize.hitTarget)
    }

    private var motion: Animation { reduceMotion ? .easeOut(duration: RickMotion.reducedFade) : .spring(RickMotion.slide) }

    /// +1 when opening `side` moves the card toward the right edge of the screen.
    private func sign(_ side: Side) -> CGFloat { (side == .chats ? 1 : -1) * (direction == .rightToLeft ? -1 : 1) }

    /// How far the card has moved toward `side`, with the give past full travel and none the other way, which would show a panel that is not drawn.
    private func travel(_ drag: Drag, _ translation: CGFloat) -> CGFloat {
        let raw = (drag.opened ? reveal : 0) + sign(drag.side) * translation
        return raw > reveal ? reveal + (raw - reveal) * Push.rubberBand : max(raw, 0)
    }

    private var live: (side: Side?, distance: CGFloat) {
        if let dragging { return (dragging.side, travel(dragging, dragging.translation)) }
        guard let side = app.openSide else { return (nil, 0) }
        return (side, reveal)
    }

    private var edgesEnabled: Bool {
        !reduceMotion && app.openSide == nil && app.sheet == nil && !app.viewer.isOpen
    }

    var body: some View {
        let travelled = live
        ZStack {
            Color.rickSolid.ignoresSafeArea()
            panel(.chats, travelled)
            panel(.rick, travelled)
            cardLayer(travelled)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
        .animation(motion, value: app.openSide)
        .background { EdgePans(enabled: edgesEnabled, direction: direction, began: begin, changed: change, ended: end, cancelled: cancel) }
        .sensoryFeedback(RickHaptic.snap, trigger: app.openSide)
        .onChange(of: app.openSide) { _, side in
            if let side {
                mounted.insert(side)
                last = side
            }
            Task { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        }
        .onChange(of: scenePhase) { dragging = nil }
        .task(id: app.openSide == nil && dragging == nil) { await unmountPanels() }
    }

    /// Once the card is back and nothing is being dragged, the panels leave the tree after the slide has finished, so a closed shell keeps no list or panel alive to re-render.
    private func unmountPanels() async {
        guard app.openSide == nil, dragging == nil, !mounted.isEmpty else { return }
        try? await Task.sleep(for: .seconds(reduceMotion ? RickMotion.reducedFade : RickMotion.slide.settlingDuration))
        if !Task.isCancelled { mounted = [] }
    }

    // MARK: card

    private func cardLayer(_ travelled: (side: Side?, distance: CGFloat)) -> some View {
        let slides = !reduceMotion
        let progress = slides && reveal > 0 ? min(travelled.distance / reveal, 1) : 0
        // The corners round once, as the card starts to move, so the clip is not redrawn with every touch.
        let shape = CardShape(radius: progress > 0 ? Push.cornerRadius : 0, insets: insets)
        let open = app.openSide
        return card
            .background(Color(uiColor: .systemBackground))
            .allowsHitTesting(open == nil)
            .accessibilityHidden(open != nil)
            .overlay {
                ZStack {
                    Color.rickShadow.opacity(Push.dim * progress).ignoresSafeArea()
                    shape.stroke(Color.rickStroke, lineWidth: RickSize.hairline * 2).opacity(progress)
                }
                .allowsHitTesting(false)
            }
            .clipShape(shape)
            .animation(motion, value: progress > 0)
            .overlay { if let open { closeTarget(open) } }
            .offset(x: slides ? (travelled.side.map { sign($0) * travelled.distance } ?? 0) : 0)
    }

    /// The peeking card is one big button: a tap closes, and a drag carries the card back.
    private func closeTarget(_ side: Side) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { app.openSide = nil }
            .gesture(
                DragGesture(minimumDistance: RickSpacing.sm, coordinateSpace: .global)
                    .onChanged { drag in
                        if dragging == nil { dragging = Drag(side: side, opened: true) }
                        dragging?.translation = drag.translation.width
                    }
                    .onEnded { drag in
                        finish(Drag(side: side, opened: true), projected: drag.predictedEndTranslation.width)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(side == .chats ? "Close chats" : "Close Rick panel")
            .accessibilityAddTraits(.isButton)
    }

    // MARK: panels

    @ViewBuilder
    private func panel(_ side: Side, _ travelled: (side: Side?, distance: CGFloat)) -> some View {
        if mounted.contains(side) || app.openSide == side || travelled.side == side {
            let open = app.openSide == side
            let slides = !reduceMotion
            let current = travelled.side ?? last
            let progress = travelled.side == side && reveal > 0 ? min(travelled.distance / reveal, 1) : 0
            let mirror: CGFloat = direction == .rightToLeft ? -1 : 1
            Group {
                switch side {
                case .chats: SidebarScreen()
                case .rick: RickPanel()
                }
            }
            .frame(width: reveal)
            .frame(maxWidth: .infinity, alignment: side == .chats ? .leading : .trailing)
            .offset(x: slides ? (side == .chats ? -1 : 1) * mirror * Push.parallax * reveal * (1 - progress) : 0)
            .opacity((slides || open) && side == current ? 1 : 0)
            .allowsHitTesting(open)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(side == .chats ? "Chats" : "Rick")
            .accessibilityHidden(!open)
            .accessibilityAddTraits(open ? .isModal : [])
            .accessibilityAction(.escape) { app.openSide = nil }
            .zIndex(slides ? 0 : 1)
        }
    }

    // MARK: edge pans

    private func begin(_ side: Side) {
        guard reveal > 0 else { return }
        mounted.insert(side)
        last = side
        if side == .rick { app.panelPath = [] }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        dragging = Drag(side: side, opened: false)
    }

    private func change(_ side: Side, _ translation: CGFloat) {
        guard dragging?.side == side else { return }
        dragging?.translation = translation
    }

    private func end(_ side: Side, _ translation: CGFloat, _ velocity: CGFloat) {
        guard let drag = dragging, drag.side == side else { return }
        finish(drag, projected: translation + velocity * Push.lookahead)
    }

    private func cancel() {
        withAnimation(motion) { dragging = nil }
    }

    /// Opens when the card, carried on by where its finger was heading, is past the commit point; otherwise it goes back.
    private func finish(_ drag: Drag, projected: CGFloat) {
        let raw = (drag.opened ? reveal : 0) + sign(drag.side) * projected
        let target: Side? = raw > reveal * Push.commit ? drag.side : nil
        withAnimation(motion) {
            app.openSide = target
            dragging = nil
        }
    }
}

/// The card's outline: a continuous rounded rectangle pushed out by the safe area, so its corners sit at the screen's corners and not at the layout's.
private struct CardShape: Shape {
    var radius: CGFloat
    let insets: EdgeInsets

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let full = CGRect(x: rect.minX - insets.leading, y: rect.minY - insets.top, width: rect.width + insets.leading + insets.trailing, height: rect.height + insets.top + insets.bottom)
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: full)
    }
}
