import RCore
import SwiftUI

/// A date field in mode strip (one day), slots (one time from a list) or range (first and last day). Nothing is written until the person picks.
/// strip and range write `2026-11-04` and `2026-11-04 to 2026-11-09`; slots write the slot's title exactly as given.
struct DatePart: View {
    let node: WidgetNode
    @Binding var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let label = node.text, !label.isEmpty { Text(label).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary) }
            switch node.mode {
            case .slots?: DateSlots(items: node.items ?? [], selection: $selection)
            case .range?: DateRange(node: node, selection: $selection)
            default: DateStrip(node: node, selection: $selection)
            }
        }
        .rickCard(.tile)
        .sensoryFeedback(.selection, trigger: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(node.summary)
    }
}

/// Days are civil dates with no zone, so they are shown through a UTC calendar that cannot shift them.
enum DateText {
    static let utc = TimeZone(secondsFromGMT: 0) ?? .gmt

    static func today() -> WidgetDates.Day {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: .now)
        return WidgetDates.Day(String(format: "%04d-%02d-%02d", parts.year ?? 2026, parts.month ?? 1, parts.day ?? 1)) ?? WidgetDates.Day(ordinal: Int(Date.now.timeIntervalSince1970 / 86_400))
    }

    static func format(_ day: WidgetDates.Day, _ style: (Date.FormatStyle) -> Date.FormatStyle) -> String {
        style(Date.FormatStyle(timeZone: utc)).format(Date(timeIntervalSince1970: TimeInterval(day.ordinal * 86_400)))
    }

    static func long(_ day: WidgetDates.Day) -> String { format(day) { $0.weekday(.wide).month(.wide).day().year() } }
    static func short(_ day: WidgetDates.Day) -> String { format(day) { $0.month(.abbreviated).day() } }
}

/// A row of day cells that scrolls sideways, with buttons at the ends for a mouse.
struct DayStrip: View {
    let days: [WidgetDates.Day]
    let selected: WidgetDates.Day?
    let isEnabled: (WidgetDates.Day) -> Bool
    let select: (WidgetDates.Day) -> Void

    @State private var anchor = 0
    @ScaledMetric private var cell: CGFloat = 52
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedIndex: Int? { days.firstIndex { $0 == selected } }

    var body: some View {
        ScrollViewReader { proxy in
            HStack(spacing: RickSpacing.xxs) {
                if days.count > 3 { page(-1, "chevron.left", "Earlier days", proxy) }
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: RickSpacing.xxs) {
                        ForEach(Array(days.enumerated()), id: \.element.ordinal) { index, day in
                            DayCell(day: day, month: index == 0 || day.day == 1, on: day == selected, enabled: isEnabled(day), width: cell) { select(day) }
                        }
                    }
                    .padding(.vertical, RickSpacing.hair)
                }
                .fixedSize(horizontal: false, vertical: true)
                if days.count > 3 { page(1, "chevron.right", "Later days", proxy) }
            }
            .focusable()
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                let from = selectedIndex ?? (key.key == .rightArrow ? -1 : days.count), step = key.key == .rightArrow ? 1 : -1
                var next = from + step
                while days.indices.contains(next), !isEnabled(days[next]) { next += step }
                if days.indices.contains(next) { select(days[next]) }
                return .handled
            }
            .task {
                anchor = selectedIndex ?? 0
                await Task.yield()
                proxy.scrollTo(days[safe: anchor]?.ordinal, anchor: .center)
            }
            .onChange(of: selected) { _, _ in
                guard let index = selectedIndex else { return }
                anchor = index
                scroll(proxy, to: index)
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int) {
        guard let day = days[safe: index] else { return }
        if reduceMotion { proxy.scrollTo(day.ordinal, anchor: .center) } else { withAnimation(RickMotion.page) { proxy.scrollTo(day.ordinal, anchor: .center) } }
    }

    private func page(_ direction: Int, _ symbol: String, _ label: String, _ proxy: ScrollViewProxy) -> some View {
        Button {
            anchor = min(max(anchor + direction * 4, 0), days.count - 1)
            scroll(proxy, to: anchor)
        } label: {
            Image(systemName: symbol).font(Font.rickRow.weight(.semibold)).foregroundStyle(Color.rickTextSecondary).frame(width: RickSize.iconAction, height: cell).rickHitTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct DayCell: View {
    let day: WidgetDates.Day
    let month: Bool
    let on: Bool
    let enabled: Bool
    let width: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: RickSpacing.hair) {
                Text(DateText.format(day) { $0.weekday(.narrow) }).font(Font.rickFootnote)
                Text("\(day.day)").font(Font.rickRowEmphasis).monospacedDigit()
                Text(month ? DateText.format(day) { $0.month(.abbreviated) } : " ").font(Font.rickFootnote).lineLimit(1)
            }
            .foregroundStyle(on ? Color.rickOnAccent : Color.rickTextPrimary)
            .frame(width: width)
            .padding(.vertical, RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(on ? Color.rickAccent : Color.rickSurface))
            .overlay(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).strokeBorder(on ? Color.rickAccent : Color.rickStroke, lineWidth: RickSize.hairline))
            .opacity(enabled ? 1 : RickOpacity.disabled)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(DateText.long(day))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// One day from a window that defaults to today and the 13 days after. The value is that day.
private struct DateStrip: View {
    let node: WidgetNode
    @Binding var selection: String?

    private var window: [WidgetDates.Day] {
        let today = DateText.today()
        let first = node.from.flatMap { WidgetDates.Day($0) } ?? today
        let last = node.to.flatMap { WidgetDates.Day($0) } ?? today.adding(days: 13)
        return last < first ? [first] : (0..<min(first.span(to: last), WidgetLimits.dateSpanDays)).map { first.adding(days: $0) }
    }

    var body: some View {
        let chosen = selection.flatMap { WidgetDates.Day($0) }
        DayStrip(days: window, selected: chosen, isEnabled: { _ in true }) { selection = $0.text }
        Text(chosen.map(DateText.long) ?? "No day picked").font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary)
    }
}
