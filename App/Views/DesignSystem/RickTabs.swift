import SwiftUI

struct RickTabItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let systemImage: String?

    init(_ id: ID, _ title: String, systemImage: String? = nil) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
    }
}

/// `header` is the notch's tab row: borderless, only the selected cell shows its label, with an optional gap for the camera. `segment` is a track of
/// equal cells for choosing one option inside content. `bar` is the Settings tab bar: a track where unselected cells collapse to icons.
enum RickTabsStyle { case header, segment, bar }

/// The one tab indicator. A glass capsule sits under the selected cell and moves like liquid: its edge toward the new cell leads on the
/// tight tier and the other edge trails on the responsive one, so it stretches across and gathers in. The label ink flips under the
/// capsule's own edge, because a copy of the labels in the selected ink is masked to the capsule. Widths are measured, never assumed.
/// Under Reduce Motion the capsule slides without stretching, and under Reduce Transparency it is a solid surface.
///
/// `header` always collapses to the selected label. `bar` collapses when every label does not fit; its unselected cells keep their icon alone. A cell without an icon always keeps its label.
struct RickTabs<ID: Hashable>: View {
    private let items: [RickTabItem<ID>]
    @Binding private var selection: ID
    private let style: RickTabsStyle
    private let gapAfter: ID?
    private let gapWidth: CGFloat

    @State private var labelWidths: [ID: CGFloat] = [:]
    @State private var available: CGFloat = 0
    @State private var lower: CGFloat = 0
    @State private var upper: CGFloat = 0
    @State private var forward = true
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isEnabled) private var isEnabled

    /// `gapAfter` leaves `gapWidth` of room after that item, centered in the row, and the indicator travels across it.
    init(_ items: [RickTabItem<ID>], selection: Binding<ID>, style: RickTabsStyle = .segment, gapAfter: ID? = nil, gapWidth: CGFloat = 0) {
        self.items = items
        _selection = selection
        self.style = style
        self.gapAfter = gapAfter
        self.gapWidth = gapWidth
    }

    private struct Metrics {
        let height: CGFloat
        let iconWidth: CGFloat
        let font: Font
        let glyph: Font
        let spacing: CGFloat
        /// Room between the track and its cells, zero when there is no track.
        let inset: CGFloat
        /// Cells share one width and never collapse.
        let equal: Bool
    }

    private var metrics: Metrics {
        switch style {
        case .header: Metrics(height: RickSize.notchTab.height, iconWidth: RickSize.notchTab.width, font: .rickCaptionMedium,
                              glyph: Font.rickBody.weight(.medium), spacing: RickSpacing.xs, inset: 0, equal: false)
        case .segment: Metrics(height: RickSize.segment, iconWidth: RickSize.segment, font: .rickRow,
                               glyph: .rickGlyph, spacing: RickSize.tabGap, inset: RickSize.tabGap, equal: true)
        case .bar: Metrics(height: RickSize.tab, iconWidth: RickSize.tab, font: .rickRow,
                           glyph: .rickTabGlyph, spacing: RickSize.tabGap, inset: RickSize.tabGap, equal: false)
        }
    }

    private let pad = RickSpacing.sm

    // MARK: Measuring

    private var measured: Bool { items.allSatisfy { labelWidths[$0.id] != nil } }
    private var inner: CGFloat { max(available - 2 * metrics.inset, 0) }
    private var selectedIndex: Int? { items.firstIndex { $0.id == selection } }

    private func leadPad(_ item: RickTabItem<ID>) -> CGFloat { item.systemImage == nil || metrics.equal ? pad : 0 }

    private func labeledWidth(_ item: RickTabItem<ID>) -> CGFloat {
        let icon = item.systemImage == nil ? 0 : metrics.iconWidth + RickSpacing.xxs
        return leadPad(item) + icon + (labelWidths[item.id] ?? 0) + pad
    }

    private struct Plan {
        let widths: [CGFloat]
        let origins: [CGFloat]
        /// The strip's width: what the cells need, or with a gap the whole row, so the gap sits at its center.
        let total: CGFloat
        let labeled: [Bool]
        let showsAll: Bool
    }

    private var plan: Plan {
        let showsAll = style != .header && measured && layout(items.map(labeledWidth)).needed <= inner
        let labeled = items.map { metrics.equal || $0.systemImage == nil || $0.id == selection || showsAll }
        let widths: [CGFloat]
        if metrics.equal {
            let count = CGFloat(max(items.count, 1))
            widths = Array(repeating: max((inner - metrics.spacing * (count - 1)) / count, 0), count: items.count)
        } else {
            widths = zip(items, labeled).map { item, on in on ? min(labeledWidth(item), max(inner, metrics.iconWidth)) : metrics.iconWidth }
        }
        let placed = layout(widths)
        return Plan(widths: widths, origins: placed.origins, total: placed.total, labeled: labeled, showsAll: showsAll)
    }

    /// What the control asks for when nobody limits it, so a parent that fits it to its content gets every label.
    private var idealWidth: CGFloat {
        let natural = items.map(labeledWidth)
        let cells = metrics.equal ? Array(repeating: natural.max() ?? 0, count: natural.count) : natural
        return layout(cells).needed + 2 * metrics.inset
    }

    /// Each cell's left edge, the width the cells need, and the width of the strip they sit in. With a gap, the strip is at least the whole row
    /// and each side is pinned to the gap's edge: the left group ends at it and the right group starts at it, so both hug the camera
    /// whichever cell is wide and a wide cell grows away from the gap.
    private func layout(_ widths: [CGFloat]) -> (origins: [CGFloat], needed: CGFloat, total: CGFloat) {
        func run(_ range: Range<Int>) -> (origins: [CGFloat], width: CGFloat) {
            var x: CGFloat = 0
            let origins = range.map { index -> CGFloat in
                defer { x += widths[index] + metrics.spacing }
                return x
            }
            return (origins, max(x - metrics.spacing, 0))
        }
        let split = gapAfter.flatMap { id in items.firstIndex { $0.id == id } }.map { $0 + 1 }
        guard let split, gapWidth > 0 else {
            let row = run(widths.indices)
            return (row.origins, row.width, row.width)
        }
        let left = run(0..<split), right = run(split..<widths.count)
        let needed = 2 * max(left.width, right.width) + gapWidth
        let total = max(inner, needed)
        let leftEdge = (total - gapWidth) / 2, rightEdge = (total + gapWidth) / 2
        return (left.origins.map { $0 + leftEdge - left.width } + right.origins.map { $0 + rightEdge }, needed, total)
    }

    // MARK: Body

    var body: some View {
        let plan = self.plan
        Color.clear
            .frame(minWidth: 0, idealWidth: idealWidth, maxWidth: .infinity)
            .frame(height: metrics.height + 2 * metrics.inset)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            .background { measuring }
            .overlay { strip(plan) }
            .opacity(measured && available > 0 ? 1 : 0)
            .opacity(isEnabled ? 1 : RickOpacity.disabled)
            .focusable(style != .header).focused($focused).focusEffectDisabled()
            .onKeyPress(.leftArrow) { move(-1) }
            .onKeyPress(.rightArrow) { move(1) }
            .onChange(of: selection) { old, new in
                forward = (items.firstIndex { $0.id == new } ?? 0) > (items.firstIndex { $0.id == old } ?? 0)
                place()
            }
            .onChange(of: labelWidths) { replace() }
            .onChange(of: available) { replace() }
            .onChange(of: plan.showsAll) { replace() }
            .onChange(of: items.map(\.id)) { replace() }
            .onChange(of: gapWidth) { replace() }
            .onAppear { replace() }
            .accessibilityElement(children: .contain)
    }

    private var measuring: some View {
        ZStack {
            ForEach(items) { item in
                Text(item.title).font(metrics.font).lineLimit(1).fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidths[item.id] = $0 }
            }
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func strip(_ plan: Plan) -> some View {
        let height = metrics.height
        let shown = selectedIndex == nil ? 0.0 : 1.0
        return ZStack(alignment: .topLeading) {
            edges { lo, hi in indicatorFill.frame(width: max(hi - lo, 0), height: height).offset(x: lo) }
                .opacity(shown)
            row(plan, flipped: false)
            row(plan, flipped: true)
                .mask {
                    edges { lo, hi in Capsule().frame(width: max(hi - lo, 0), height: height).offset(x: lo) }
                        .opacity(shown)
                        .frame(width: plan.total, height: height, alignment: .topLeading)
                }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .frame(width: plan.total, height: height, alignment: .topLeading)
        .padding(metrics.inset)
        .background {
            if metrics.inset > 0 { Capsule().fill(Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)) }
        }
        .rickAnimation(.morph, value: selection)
    }

    @ViewBuilder private var indicatorFill: some View {
        if reduceTransparency {
            Capsule().fill(Color.rickSurfaceActive)
        } else {
            Capsule().fill(Color.rickSurface).glassEffect(.regular, in: .capsule)
        }
    }

    /// The indicator's two edges, each animated on its own. One value holding both would put them on one spring.
    private func edges<Content: View>(@ViewBuilder _ content: @escaping (CGFloat, CGFloat) -> Content) -> some View {
        RickEdge(value: lower) { lo in
            RickEdge(value: upper) { hi in content(lo, hi) }
                .animation(RickMotion.edge(leading: forward, reduceMotion: reduceMotion), value: upper)
        }
        .animation(RickMotion.edge(leading: !forward, reduceMotion: reduceMotion), value: lower)
    }

    /// The cells at their places. The flipped copy has the selected ink and no controls; it shows only under the indicator.
    private func row(_ plan: Plan, flipped: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Group {
                    if flipped {
                        face(item, width: plan.widths[index], labeled: plan.labeled[index], ink: Color.rickTextPrimary)
                    } else {
                        cell(item, width: plan.widths[index], labeled: plan.labeled[index])
                    }
                }
                .offset(x: plan.origins[index])
            }
        }
        .frame(width: plan.total, height: metrics.height, alignment: .topLeading)
    }

    private func cell(_ item: RickTabItem<ID>, width: CGFloat, labeled: Bool) -> some View {
        Cell(title: item.title, selected: item.id == selection) {
            if style != .header { focused = true }
            selection = item.id
        } face: { lit in
            face(item, width: width, labeled: labeled, ink: lit ? Color.rickTextPrimary : Color.rickTextSecondary)
        }
    }

    /// Owns its own pointer state, so the pointer crossing the row redraws the cell it enters or leaves and not the whole control.
    private struct Cell<Face: View>: View {
        let title: String
        let selected: Bool
        let action: () -> Void
        @ViewBuilder let face: (_ lit: Bool) -> Face
        @State private var lit = false

        var body: some View {
            Button(action: action) {
                face(lit)
                    .background { Capsule().fill(Color.rickSurfaceHover).opacity(lit && !selected ? 1 : 0) }
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { lit = $0 }
            .rickAnimation(.press, value: lit)
            .pointerStyle(.link)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private func face(_ item: RickTabItem<ID>, width: CGFloat, labeled: Bool, ink: Color) -> some View {
        HStack(spacing: RickSpacing.xxs) {
            if let image = item.systemImage {
                Image(systemName: image).font(metrics.glyph).frame(width: metrics.iconWidth, height: metrics.height)
            }
            Text(item.title).font(metrics.font).lineLimit(1).minimumScaleFactor(0.8)
                .fixedSize(horizontal: !metrics.equal, vertical: false)
                .opacity(labeled ? 1 : 0)
                .rickAnimation(labeled ? .reveal : .dismiss, value: labeled)
        }
        .foregroundStyle(ink)
        .padding(.leading, leadPad(item))
        .padding(.trailing, metrics.equal ? pad : 0)
        .frame(width: width, height: metrics.height, alignment: metrics.equal ? .center : .leading)
        .clipped()
    }

    // MARK: Placing

    private func place() {
        guard let index = selectedIndex else { return }
        let plan = self.plan
        lower = plan.origins[index]
        upper = lower + plan.widths[index]
    }

    /// A layout change, such as a resize or a measured label, moves the indicator to where it belongs without traveling.
    private func replace() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { place() }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard let index = selectedIndex, items.indices.contains(index + step) else { return .ignored }
        selection = items[index + step].id
        return .handled
    }
}

extension View {
    /// Content swap for a tab body: blur-through plus a small directional slide; forward = moving to a later tab.
    /// Put it on the body inside a container that stays, such as a `ZStack`, so the old body leaves as the new one arrives.
    func rickSwap<V: Hashable>(_ value: V, forward: Bool) -> some View {
        modifier(RickSwap(value: value, forward: forward))
    }
}

/// The new body sharpens in while it slides from the side it comes from, after the old one has cleared. The old one only fades.
private struct RickSwap<V: Hashable>: ViewModifier {
    let value: V
    let forward: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .id(value)
            .transition(transition)
            .animation(RickMotion.animation(.reveal, reduceMotion: reduceMotion), value: value)
    }

    private var transition: AnyTransition {
        let slide = forward ? RickMotion.swapSlide : -RickMotion.swapSlide
        let insertion = reduceMotion ? AnyTransition.opacity : AnyTransition(SwapIn(slide: slide))
        return .asymmetric(insertion: insertion.animation(RickMotion.animation(.reveal, reduceMotion: reduceMotion)),
                           removal: AnyTransition.opacity.animation(RickMotion.animation(.dismiss, reduceMotion: reduceMotion)))
    }
}

private struct SwapIn: Transition {
    let slide: CGFloat

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .blur(radius: phase.isIdentity ? 0 : RickMotion.swapBlur)
            .offset(x: phase.isIdentity ? 0 : slide)
    }
}
