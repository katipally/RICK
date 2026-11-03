import RCore
import SwiftUI

/// Day cells in week columns over the window, shaded by quartile of the active days.
struct HeatmapPart: View {
    let node: WidgetNode
    @State private var width: CGFloat = 0
    @State private var selected: Int?

    private static let gap: CGFloat = 2, monthRow: CGFloat = 14, cellRange: ClosedRange<CGFloat> = 8...16

    private struct Model {
        let first: WidgetDates.Day, last: WidgetDates.Day
        let offset: Int
        let weeks: Int
        let values: [Int: Double]
        let cuts: [Double]
        let streak: Int

        init?(_ node: WidgetNode, firstWeekday: Int) {
            guard let window = node.heatWindow, window.from <= window.to else { return nil }
            var sums: [Int: Double] = [:]
            for point in node.points ?? [] {
                guard let day = WidgetDates.Day(point.label), window.from <= day, day <= window.to, point.value.isFinite else { continue }
                sums[day.ordinal, default: 0] += point.value
            }
            first = window.from; last = window.to
            offset = ((first.weekday - (firstWeekday - 1)) % 7 + 7) % 7
            weeks = (offset + first.span(to: last) + 6) / 7
            values = sums.filter { $0.value > 0 }
            let sorted = values.values.sorted()
            cuts = sorted.isEmpty ? [] : [sorted[sorted.count / 4], sorted[sorted.count / 2], sorted[sorted.count * 3 / 4]]
            var best = 0, run = 0
            for ordinal in first.ordinal...last.ordinal { run = values[ordinal] == nil ? 0 : run + 1; best = max(best, run) }
            streak = best
        }

        func level(_ value: Double) -> Int { value <= 0 ? 0 : 1 + cuts.filter { value > $0 }.count }
        func slot(_ ordinal: Int) -> (week: Int, row: Int) { let n = ordinal - first.ordinal + offset; return (n / 7, n % 7) }
    }

    private var model: Model? { Model(node, firstWeekday: Calendar.current.firstWeekday) }
    private var color: Color { (node.tone ?? .accent).color }
    private func shade(_ level: Int) -> Color { level == 0 ? Color.rickTextTertiary.opacity(RickOpacity.tint) : color.opacity([0, 0.3, 0.5, 0.75, 1][level]) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            if let model, !model.values.isEmpty {
                grid(model)
                Text(readout(model)).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                legend
            } else {
                Text("No activity").font(Font.rickRow).foregroundStyle(Color.rickTextSecondary)
            }
        }
        .rickCard(.tile)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
        .accessibilityValue(model.map { "Longest streak \($0.streak) day\($0.streak == 1 ? "" : "s")" } ?? "")
    }

    private func grid(_ model: Model) -> some View {
        let labelWidth: CGFloat = 22, spans = CGFloat(model.weeks)
        let fit = (width - labelWidth - Self.gap) / spans - Self.gap
        let cell = min(max(fit, Self.cellRange.lowerBound), Self.cellRange.upperBound), pitch = cell + Self.gap
        let showWeekdays = cell >= 10
        let size = CGSize(width: spans * pitch, height: Self.monthRow + 7 * pitch)
        return HStack(alignment: .top, spacing: Self.gap) {
            if showWeekdays {
                VStack(alignment: .trailing, spacing: Self.gap) {
                    Color.clear.frame(width: 0, height: Self.monthRow - Self.gap)
                    ForEach(0..<7, id: \.self) { row in
                        Text(row % 2 == 1 ? weekdayName(row) : " ").font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(1).frame(width: labelWidth - Self.gap, height: cell, alignment: .trailing)
                    }
                }
                .frame(width: labelWidth - Self.gap)
            }
            if fit < Self.cellRange.lowerBound {
                ScrollView(.horizontal, showsIndicators: false) { canvas(model, cell: cell, pitch: pitch, size: size) }
                    .defaultScrollAnchor(.trailing)
            } else {
                canvas(model, cell: cell, pitch: pitch, size: size)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private func canvas(_ model: Model, cell: CGFloat, pitch: CGFloat, size: CGSize) -> some View {
        Canvas { context, _ in
            let radius = cell * 0.22
            var lastLabel = -100
            for ordinal in model.first.ordinal...model.last.ordinal {
                let day = WidgetDates.Day(ordinal: ordinal), slot = model.slot(ordinal)
                let rect = CGRect(x: CGFloat(slot.week) * pitch, y: Self.monthRow + CGFloat(slot.row) * pitch, width: cell, height: cell)
                let level = model.level(model.values[ordinal] ?? 0)
                context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(shade(level)))
                if selected == ordinal { context.stroke(Path(roundedRect: rect.insetBy(dx: -1, dy: -1), cornerRadius: radius + 1), with: .color(Color.rickTextPrimary), lineWidth: 1.5) }
                if day.day <= 7, slot.row == 0 || ordinal == model.first.ordinal, slot.week - lastLabel >= 3 {
                    lastLabel = slot.week
                    context.draw(context.resolve(Text(monthName(day.month)).font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary)), at: CGPoint(x: rect.minX, y: 0), anchor: .topLeading)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): selected = ordinal(at: point, model: model, pitch: pitch)
            case .ended: selected = nil
            }
        }
        .gesture(SpatialTapGesture().onEnded { tap in
            let hit = ordinal(at: tap.location, model: model, pitch: pitch)
            selected = hit == selected ? nil : hit
        })
    }

    private func ordinal(at point: CGPoint, model: Model, pitch: CGFloat) -> Int? {
        let week = Int(point.x / pitch), row = Int((point.y - Self.monthRow) / pitch)
        guard point.x >= 0, point.y >= Self.monthRow, (0..<7).contains(row), (0..<model.weeks).contains(week) else { return nil }
        let ordinal = model.first.ordinal + week * 7 + row - model.offset
        return (model.first.ordinal...model.last.ordinal).contains(ordinal) ? ordinal : nil
    }

    private func readout(_ model: Model) -> String {
        let unit = node.unit.map { " " + $0 } ?? ""
        if let selected {
            let day = WidgetDates.Day(ordinal: selected)
            return "\(Calendar.current.shortWeekdaySymbols[day.weekday]) \(day.text): \((model.values[selected] ?? 0).cardNumber)\(unit)"
        }
        return "\(model.values.count) active day\(model.values.count == 1 ? "" : "s"), longest streak \(model.streak)"
    }

    private var legend: some View {
        HStack(spacing: RickSpacing.xxs) {
            Text("Less").font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            ForEach(0..<5, id: \.self) { RoundedRectangle(cornerRadius: 2).fill(shade($0)).frame(width: 10, height: 10) }
            Text("More").font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
        .accessibilityHidden(true)
    }

    private func weekdayName(_ row: Int) -> String {
        Calendar.current.veryShortWeekdaySymbols[(Calendar.current.firstWeekday - 1 + row) % 7]
    }

    private func monthName(_ month: Int) -> String { Calendar.current.shortMonthSymbols[month - 1] }
}
