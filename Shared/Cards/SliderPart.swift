import RCore
import SwiftUI

/// A slider in mode stepper (one number, minus and plus) or range (two thumbs). Both write `WidgetValue` text: `3`, or `20 to 80`.
/// Nil means the person has not moved it: a stepper shows `value`, a range shows the full span.
struct SliderPart: View {
    let node: WidgetNode
    @Binding var selection: String?

    @State private var dragging: Thumb?
    @ScaledMetric private var thumbSize: CGFloat = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Thumb { case lower, upper }

    private var low: Double { node.min.flatMap { $0.isFinite ? $0 : nil } ?? 0 }
    private var high: Double { node.max.flatMap { $0.isFinite && $0 > low ? $0 : nil } ?? low + 1 }
    private var span: Double { high - low }
    private var step: Double { node.step.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (span >= 10 ? 1 : span / 100) }

    /// Nearest step from `low`, or `high` itself when it is nearer than the last step.
    private func snap(_ value: Double) -> Double {
        let onGrid = min(max(low + ((value - low) / step).rounded() * step, low), high)
        return abs(value - high) < abs(value - onGrid) ? high : onGrid
    }

    private func show(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...4))) }

    private var current: Double { snap(selection.flatMap(Double.init) ?? node.value ?? low) }

    private var bounds: (low: Double, high: Double) {
        let parts = selection?.components(separatedBy: " to ") ?? []
        guard parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]) else { return (low, high) }
        return (snap(min(a, b)), snap(max(a, b)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            header
            if node.mode == .range { track } else { stepper }
            ViewThatFits(in: .horizontal) {
                HStack { Text(show(low)); Spacer(minLength: RickSpacing.sm); Text(show(high)) }
                VStack(alignment: .leading) { Text(show(low)); Text(show(high)) }
            }
            .font(Font.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
        }
        .rickCard(.tile)
        .sensoryFeedback(.selection, trigger: selection)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            if let label = node.text, !label.isEmpty { Text(label).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 0)
            if node.mode == .range { Text("\(show(bounds.low)) to \(show(bounds.high))").font(Font.rickRowEmphasis).monospacedDigit().foregroundStyle(Color.rickTextPrimary) }
        }
    }

    // MARK: stepper

    private func move(by direction: Int) { selection = WidgetValue.number(snap(current + Double(direction) * step)) }

    private var stepper: some View {
        HStack(spacing: RickSpacing.md) {
            StepButton(symbol: "minus", label: "Decrease", enabled: current > low) { move(by: -1) }
            Text(show(current)).font(Font.rickRowEmphasis).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity)
            StepButton(symbol: "plus", label: "Increase", enabled: current < high) { move(by: 1) }
        }
        .focusable()
        .onKeyPress(keys: [.upArrow, .rightArrow, "+", "="]) { _ in move(by: 1); return .handled }
        .onKeyPress(keys: [.downArrow, .leftArrow, "-"]) { _ in move(by: -1); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.text ?? "Number")
        .accessibilityValue(show(current))
        .accessibilityAdjustableAction { move(by: $0 == .increment ? 1 : -1) }
    }

    // MARK: range

    private func commit(_ lower: Double, _ upper: Double) { selection = WidgetValue.range(lower, upper) }

    private func set(_ thumb: Thumb, to value: Double) {
        let now = bounds, gap = min(step, span), snapped = snap(value)
        switch thumb {
        case .lower: commit(min(snapped, now.high - gap), now.high)
        case .upper: commit(now.low, max(snapped, now.low + gap))
        }
    }

    private func nudge(_ thumb: Thumb, _ direction: Int) {
        let now = bounds
        set(thumb, to: (thumb == .lower ? now.low : now.high) + Double(direction) * step)
    }

    private var track: some View {
        GeometryReader { geometry in
            let run = max(geometry.size.width - thumbSize, 1), now = bounds
            let position = { (value: Double) in thumbSize / 2 + CGFloat((value - low) / span) * run }
            let value = { (x: CGFloat) in low + Double((x - thumbSize / 2) / run) * span }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.rickStroke).frame(height: RickSize.track)
                Capsule().fill(Color.rickAccent).frame(width: max(position(now.high) - position(now.low), 0), height: RickSize.track).offset(x: position(now.low))
                handle(.lower, value: now.low).position(x: position(now.low), y: geometry.size.height / 2)
                handle(.upper, value: now.high).position(x: position(now.high), y: geometry.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let origin = value(drag.startLocation.x)
                    let thumb = dragging ?? (abs(origin - now.low) < abs(origin - now.high) || (origin <= now.low && now.low == now.high) ? Thumb.lower : .upper)
                    dragging = thumb
                    set(thumb, to: value(drag.location.x))
                }
                .onEnded { _ in dragging = nil })
        }
        .frame(height: max(RickSize.hitTarget, thumbSize + RickSpacing.md))
    }

    private func handle(_ thumb: Thumb, value: Double) -> some View {
        Circle().fill(Color.rickOnAccent)
            .frame(width: thumbSize, height: thumbSize)
            .overlay(Circle().strokeBorder(Color.rickAccent, lineWidth: dragging == thumb ? 3 : 2))
            .shadow(color: .rickShadow, radius: 1.5, y: 1)
            .scaleEffect(dragging == thumb && !reduceMotion ? 1.12 : 1)
            .focusable()
            .onKeyPress(keys: [.upArrow, .rightArrow]) { _ in nudge(thumb, 1); return .handled }
            .onKeyPress(keys: [.downArrow, .leftArrow]) { _ in nudge(thumb, -1); return .handled }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(thumb == .lower ? "Minimum" : "Maximum")
            .accessibilityValue(show(value))
            .accessibilityAdjustableAction { nudge(thumb, $0 == .increment ? 1 : -1) }
    }
}

/// A round button that repeats while held, after a short delay so a tap steps once.
private struct StepButton: View {
    let symbol: String
    let label: String
    let enabled: Bool
    let act: () -> Void

    @State private var repeating: Task<Void, Never>?
    @ScaledMetric private var size: CGFloat = 36

    var body: some View {
        Image(systemName: symbol).font(Font.rickRowEmphasis)
            .foregroundStyle(Color.rickTextPrimary)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.rickSurface))
            .overlay(Circle().strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline))
            .opacity(enabled ? 1 : RickOpacity.disabled)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in begin() }.onEnded { _ in end() })
            .onDisappear(perform: end)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, act)
    }

    private func begin() {
        guard repeating == nil else { return }
        act()
        repeating = Task {
            try? await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled { act(); try? await Task.sleep(for: .milliseconds(80)) }
        }
    }

    private func end() { repeating?.cancel(); repeating = nil }
}
