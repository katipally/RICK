import RCore
import SwiftUI

/// Ticks once per second up to the deadline and then stops, so a finished or off-screen timer does no work.
struct CountdownSchedule: TimelineSchedule {
    let deadline: Date

    func entries(from start: Date, mode: Mode) -> some Sequence<Date> {
        let remaining = Int(max(0, deadline.timeIntervalSince(start)).rounded(.up))
        return sequence(state: (started: false, left: remaining - 1)) { state in
            guard state.started else { state.started = true; return start }
            guard state.left >= 0 else { return nil }
            defer { state.left -= 1 }
            return deadline.addingTimeInterval(-Double(state.left))
        }
    }
}

/// A countdown to a deadline Rick stamped when it showed the card. It never alerts anyone and holds nothing awake.
struct TimerPart: View {
    let node: WidgetNode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric private var digits = 34.0

    private var total: Double { max(1, node.value ?? 1) }

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(2).multilineTextAlignment(.center).accessibilityHidden(true) }
            if let (from, to) = node.deadline {
                TimelineView(CountdownSchedule(deadline: to)) { context in
                    dial(left: Int(max(0, to.timeIntervalSince(context.date)).rounded(.up)), length: max(1, to.timeIntervalSince(from)))
                }
            } else {
                dial(left: Int(total), length: total)
            }
        }
        .frame(maxWidth: .infinity)
        .rickCard(.tile)
    }

    private func dial(left: Int, length: Double) -> some View {
        let done = left == 0, urgent = !done && (left <= 10 || Double(left) <= length * 0.1)
        let color = done ? Color.rickSuccess : urgent ? Color.rickWarning : Color.rickAccent
        return ZStack {
            Circle().stroke(Color.rickStroke, lineWidth: 8)
            Circle().trim(from: 0, to: min(1, Double(left) / length))
                .stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .linear(duration: 1), value: left)
            Text(done ? "Done" : Self.clock(left)).font(.system(size: digits, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(done ? Color.rickSuccess : Color.rickTextPrimary)
                .lineLimit(1).minimumScaleFactor(0.4).padding(.horizontal, RickSpacing.lg + RickSpacing.sm)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 160)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
        .accessibilityValue(done ? "Done" : Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)))
    }

    private static func clock(_ seconds: Int) -> String {
        let s = String(format: "%02d", seconds % 60)
        return seconds >= 3_600 ? "\(seconds / 3_600):" + String(format: "%02d", seconds % 3_600 / 60) + ":" + s : "\(seconds / 60):" + s
    }
}
