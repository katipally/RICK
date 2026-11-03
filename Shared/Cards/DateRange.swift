import RCore
import SwiftUI

/// A one-month grid: tap the first day, then the last. The range is written only once both are picked. `max` is the longest span in days, counting both ends.
struct DateRange: View {
    let node: WidgetNode
    @Binding var selection: String?

    @State private var start: WidgetDates.Day?
    @State private var month: Int?
    @ScaledMetric private var reach: CGFloat = 340

    private typealias Day = WidgetDates.Day

    private var first: Day { node.from.flatMap { Day($0) } ?? DateText.today() }
    private var last: Day { max(first, node.to.flatMap { Day($0) } ?? first) }
    private var longest: Int { node.max.map { Int($0) } ?? WidgetLimits.dateSpanDays }

    private var chosen: (from: Day, to: Day)? {
        let parts = selection?.components(separatedBy: " to ") ?? []
        guard parts.count == 2, let a = Day(parts[0]), let b = Day(parts[1]), a <= b else { return nil }
        return (a, b)
    }

    private static func index(_ day: Day) -> Int { day.year * 12 + day.month - 1 }

    private var shown: Int { min(max(month ?? Self.index(chosen?.from ?? first), Self.index(first)), Self.index(last)) }

    private func pick(_ day: Day) {
        if let from = start, day >= from {
            selection = WidgetValue.days(from, day)
            start = nil
        } else {
            start = day
            selection = nil
        }
    }

    private func isEnabled(_ day: Day) -> Bool {
        guard first <= day, day <= last else { return false }
        return start.map { day < $0 || $0.span(to: day) <= longest } ?? true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            header
            weekdays
            grid
            Text(summary).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: reach, alignment: .leading)
    }

    private var summary: String {
        let limit = node.max.map { " Up to \($0.formatted()) days." } ?? ""
        if let start { return "\(DateText.short(start)), now pick the last day." + limit }
        guard let chosen else { return "Pick the first day." + limit }
        let days = chosen.from.span(to: chosen.to)
        return "\(DateText.short(chosen.from)) to \(DateText.short(chosen.to)), \(days) \(days == 1 ? "day" : "days")"
    }

    private var header: some View {
        let monthStart = Day(String(format: "%04d-%02d-01", shown / 12, shown % 12 + 1)) ?? first
        return HStack {
            arrow("chevron.left", "Previous month", enabled: shown > Self.index(first)) { month = shown - 1 }
            Text(DateText.format(monthStart) { $0.month(.wide).year() }).font(Font.rickRow.weight(.semibold)).foregroundStyle(Color.rickTextPrimary).frame(maxWidth: .infinity)
            arrow("chevron.right", "Next month", enabled: shown < Self.index(last)) { month = shown + 1 }
        }
    }

    private func arrow(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(Font.rickRow.weight(.semibold)).frame(width: 32, height: 32).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(Color.rickTextSecondary).opacity(enabled ? 1 : RickOpacity.disabled).disabled(!enabled).accessibilityLabel(label)
    }

    private var weekdays: some View {
        let symbols = Calendar.current.veryShortStandaloneWeekdaySymbols, begin = Calendar.current.firstWeekday - 1
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: RickSpacing.hair), count: 7), spacing: RickSpacing.hair) {
            ForEach(0..<7, id: \.self) { Text(symbols[(begin + $0) % 7]).font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true) }
        }
    }

    private var grid: some View {
        let monthStart = Day(String(format: "%04d-%02d-01", shown / 12, shown % 12 + 1)) ?? first
        let length = (28...31).last { monthStart.adding(days: $0 - 1).month == monthStart.month } ?? 28
        let blanks = (monthStart.weekday - (Calendar.current.firstWeekday - 1) + 7) % 7
        let range = start.map { ($0, $0) } ?? chosen.map { ($0.from, $0.to) }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: RickSpacing.hair), count: 7), spacing: RickSpacing.hair) {
            ForEach(0..<blanks, id: \.self) { _ in Color.clear.aspectRatio(1, contentMode: .fit) }
            ForEach(0..<length, id: \.self) { offset in
                let day = monthStart.adding(days: offset)
                cell(day, range: range)
            }
        }
    }

    private func cell(_ day: Day, range: (Day, Day)?) -> some View {
        let edge = range.map { day == $0.0 || day == $0.1 } ?? false
        let inside = range.map { $0.0 < day && day < $0.1 } ?? false
        let band = Color.rickAccent.opacity(RickOpacity.tint)
        let sweep: [Gradient.Stop]? = {
            guard let range, range.0 < range.1 else { return nil }
            if day == range.0 { return [.init(color: .clear, location: 0.5), .init(color: band, location: 0.5)] }
            if day == range.1 { return [.init(color: band, location: 0.5), .init(color: .clear, location: 0.5)] }
            return nil
        }()
        return Button { pick(day) } label: {
            Text("\(day.day)").font(Font.rickRow).monospacedDigit().minimumScaleFactor(0.5).lineLimit(1)
                .foregroundStyle(edge ? Color.rickOnAccent : Color.rickTextPrimary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { if edge { Circle().fill(Color.rickAccent) } }
                .background { if let sweep { LinearGradient(stops: sweep, startPoint: .leading, endPoint: .trailing) } else if inside { band } }
                .aspectRatio(1, contentMode: .fit)
                .opacity(isEnabled(day) ? 1 : RickOpacity.disabled)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled(day))
        .accessibilityLabel(DateText.long(day))
        .accessibilityAddTraits(edge ? .isSelected : [])
    }
}
