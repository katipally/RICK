import AppKit
import SwiftUI

struct RickTabItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let systemImage: String?
    /// Unseen things behind this tab, shown as a count beside its label while the label shows.
    let badge: Int

    init(_ id: ID, _ title: String, systemImage: String? = nil, badge: Int = 0) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.badge = badge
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
    @Environment(\.layoutDirection) private var direction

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
            .contentShape(.focusEffect, Capsule())
            .focusable().focused($focused)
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
            .accessibilityRepresentation {
                Picker("", selection: $selection) {
                    ForEach(items) { Text($0.badge > 0 ? "\($0.title), \($0.badge) unread" : $0.title).tag($0.id) }
                }
                .pickerStyle(.segmented)
            }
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
            edges { lo, hi in indicatorFill.frame(width: max(hi - lo, 0), height: height).offset(x: lead(lo)) }
                .opacity(shown)
            row(plan, flipped: false)
            row(plan, flipped: true)
                .mask {
                    edges { lo, hi in Capsule().frame(width: max(hi - lo, 0), height: height).offset(x: lead(lo)) }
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

    /// An offset from the leading edge: `offset` is not mirrored right to left, the `topLeading` frames around it are.
    private func lead(_ x: CGFloat) -> CGFloat { direction == .rightToLeft ? -x : x }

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
                .offset(x: lead(plan.origins[index]))
            }
        }
        .frame(width: plan.total, height: metrics.height, alignment: .topLeading)
    }

    private func cell(_ item: RickTabItem<ID>, width: CGFloat, labeled: Bool) -> some View {
        Cell(title: item.title, selected: item.id == selection) {
            if style != .header { focused = true }
            selection = item.id
        } face: { ink in
            face(item, width: width, labeled: labeled, ink: ink)
        }
    }

    /// Owns its own pointer state, so the pointer crossing the row redraws the cell it enters or leaves and not the whole control.
    /// The lit ink is a second copy of the face that fades in over the first: fading a color re-resolves two dynamic colors and redraws the glyphs every frame, a fade of opacity does neither.
    private struct Cell<Face: View>: View {
        let title: String
        let selected: Bool
        let action: () -> Void
        @ViewBuilder let face: (_ ink: Color) -> Face
        @State private var lit = false

        var body: some View {
            Button(action: action) {
                face(Color.rickTextSecondary)
                    .overlay { face(Color.rickTextPrimary).opacity(lit ? 1 : 0).accessibilityHidden(true) }
                    .background { Capsule().fill(Color.rickSurfaceHover).opacity(lit && !selected ? 1 : 0) }
                    .rickHitTarget()
            }
            .buttonStyle(.plain)
            .onHover { lit = $0 }
            .rickAnimation(.press, value: lit)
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
            if labeled { RickBadge(count: item.badge).layoutPriority(1) }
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
    /// Content swap for a tab body: a fade plus a small directional slide; forward = moving to a later tab.
    /// Put it on the body inside a container that stays, such as a `ZStack`, so the old body leaves as the new one arrives.
    /// `animated` false swaps at once, for a change that happens while the body is out of sight.
    func rickSwap<V: Hashable>(_ value: V, forward: Bool, animated: Bool = true) -> some View {
        modifier(RickSwap(value: value, forward: forward, animated: animated))
    }

    /// `task` that waits out the tab swap first, so a refresh's redraw never lands in the middle of the transition. Cancelled and restarted when `id` changes.
    /// `waits` false starts at once, for a view with nothing to show yet, where the wait is only a longer spinner.
    func taskAfterSwap<ID: Equatable>(id: ID, waits: Bool = true, _ action: @escaping @MainActor () async -> Void) -> some View {
        modifier(TaskAfterSwap(id: id, waits: waits, action: action))
    }

    /// A tab body that stays mounted while another shows, so coming back to it rebuilds nothing. Out of sight it fades and slides out to `slide`
    /// points, takes no input, is hidden from VoiceOver and reads as hidden (`rickContentHidden`), so its animations and polling stop.
    func rickKept(shown: Bool, slide: CGFloat) -> some View {
        modifier(RickKept(shown: shown, slide: slide))
    }
}

/// The new body slides in from the side it comes from after the old one has cleared. The old one only fades.
private struct RickSwap<V: Hashable>: ViewModifier {
    let value: V
    let forward: Bool
    let animated: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction

    func body(content: Content) -> some View {
        content
            .id(value)
            .transition(transition)
            .animation(animated ? RickMotion.animation(.reveal, reduceMotion: reduceMotion) : nil, value: value)
    }

    private var transition: AnyTransition {
        // A later tab arrives from the trailing side, which is the left right to left, and `offset` is not mirrored.
        let fromRight = forward != (direction == .rightToLeft)
        let slide = fromRight ? RickMotion.swapSlide : -RickMotion.swapSlide
        let insertion = reduceMotion ? AnyTransition.opacity : AnyTransition(SwapIn(slide: slide))
        return .asymmetric(insertion: insertion.animation(RickMotion.animation(.reveal, reduceMotion: reduceMotion)),
                           removal: AnyTransition.opacity.animation(RickMotion.animation(.dismiss, reduceMotion: reduceMotion)))
    }
}

private struct TaskAfterSwap<ID: Equatable>: ViewModifier {
    let id: ID
    let waits: Bool
    let action: @MainActor () async -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.task(id: id) {
            if waits { try? await Task.sleep(for: RickMotion.swapSettle(reduceMotion: reduceMotion)) }
            guard !Task.isCancelled else { return }
            await action()
        }
    }
}

private struct RickKept: ViewModifier {
    let shown: Bool
    let slide: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    /// Out of sight for good: the fade-out is over, so the AppKit views behind it can leave the accessibility tree.
    @State private var retired = false
    @State private var fence = AppKitFence()

    func body(content: Content) -> some View {
        content
            .transformEnvironment(\.rickContentHidden) { $0 = $0 || !shown }
            .opacity(shown ? 1 : 0)
            .offset(x: shown || reduceMotion ? 0 : (direction == .rightToLeft ? -slide : slide))
            .allowsHitTesting(shown)
            // Never `accessibilityHidden(false)`: an enclosing false un-hides everything hidden beneath it.
            .accessibilityHidden(true, isEnabled: !shown)
            .animation(RickMotion.animation(shown ? .reveal : .dismiss, reduceMotion: reduceMotion), value: shown)
            .background(AppKitFenceMarker(fence: fence, retired: retired, isStart: true))
            .overlay(AppKitFenceMarker(fence: fence, retired: retired, isStart: false))
            .task(id: shown) {
                if shown { retired = false; return }
                try? await Task.sleep(for: RickMotion.swapSettle(reduceMotion: reduceMotion))
                if !Task.isCancelled { retired = true }
            }
    }
}

/// The AppKit views a SwiftUI subtree puts in its window, which `accessibilityHidden` leaves exposed (a scroll view, a text field). SwiftUI adds them to the hosting
/// view in the order the subtree draws, so those between a marker drawn first and one drawn last are the subtree's own.
@MainActor
final class AppKitFence {
    private weak var start: NSView?
    private weak var end: NSView?
    private var hidden: [WeakView] = []

    private struct WeakView { weak var view: NSView? }

    func mark(_ view: NSView, isStart: Bool, retired: Bool) {
        if isStart { start = view } else { end = view }
        guard !isStart else { return }
        if retired { hideBetween() } else { hidden.forEach { $0.view?.isHidden = false }; hidden = [] }
    }

    /// O(views in the hosting view), once per change of `retired`.
    private func hideBetween() {
        guard let start, let end, let common = start.commonAncestor(with: end) else { return }
        let ordered = common.subviews
        guard let first = ordered.firstIndex(where: { start.isDescendant(of: $0) }), let last = ordered.firstIndex(where: { end.isDescendant(of: $0) }), first < last else { return }
        for view in ordered[(first + 1)..<last] where !view.isHidden {
            view.isHidden = true
            hidden.append(WeakView(view: view))
        }
    }
}

private extension NSView {
    func commonAncestor(with other: NSView) -> NSView? {
        var up: NSView? = self
        while let view = up {
            if other.isDescendant(of: view) { return view }
            up = view.superview
        }
        return nil
    }
}

/// Invisible to hit-testing: as an overlay it would otherwise take the wheel and clicks meant for the subtree beneath.
private final class FenceMarkerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct AppKitFenceMarker: NSViewRepresentable {
    let fence: AppKitFence
    let retired: Bool
    let isStart: Bool

    func makeNSView(context: Context) -> NSView {
        let view = FenceMarkerView()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { fence.mark(view, isStart: isStart, retired: retired) }
}

private struct SwapIn: Transition {
    let slide: CGFloat

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .offset(x: phase.isIdentity ? 0 : slide)
    }
}
