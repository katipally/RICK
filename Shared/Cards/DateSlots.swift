import RCore
import SwiftUI

/// Time slots grouped by day. A slot with an offset is an instant shown in the viewer's zone; one without is wall-clock time shown as written.
struct DateSlots: View {
    let items: [WidgetNode.Item]
    @Binding var selection: String?

    @State private var chosenDay: WidgetDates.Day?

    private struct Slot {
        let item: WidgetNode.Item
        let moment: WidgetDates.Moment
        let day: WidgetDates.Day
        var open: Bool { item.status != .failed }
        var instant: Bool { moment.offset != nil }
        var time: String {
            Date(timeIntervalSince1970: TimeInterval(moment.key)).formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: instant ? .current : DateText.utc))
        }
    }

    private var slots: [Slot] {
        items.compactMap { item in
            guard let moment = WidgetDates.Moment(item.title) else { return nil }
            var day = moment.day
            if moment.instant != nil {
                let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(moment.key)))
                day = WidgetDates.Day(String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)) ?? moment.day
            }
            return Slot(item: item, moment: moment, day: day)
        }
        .sorted { $0.moment.key < $1.moment.key }
    }

    var body: some View {
        let all = slots, days = Array(Set(all.map(\.day))).sorted()
        let openDays = Set(all.filter(\.open).map(\.day))
        let picked = all.first { $0.item.title == selection }
        let day = [chosenDay, picked?.day].compactMap { $0 }.first(where: days.contains) ?? days.first(where: openDays.contains) ?? days.first
        let zone = all.contains { slot in slot.moment.instant.map { TimeZone.current.secondsFromGMT(for: $0) != slot.moment.offset } ?? false }

        if openDays.isEmpty {
            Text("No times left").font(Font.rickBody).foregroundStyle(Color.rickTextSecondary)
        } else {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if days.count > 1 { DayStrip(days: days, selected: day, isEnabled: openDays.contains) { chosenDay = $0 } }
                if let day { Text(DateText.long(day)).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: RickSpacing.sm)], alignment: .leading, spacing: RickSpacing.sm) {
                    ForEach(all.filter { $0.day == day }, id: \.item.title) { slot in
                        let on = slot.item.title == selection
                        Button { selection = slot.item.title } label: {
                            Text(slot.time).font(Font.rickRow).monospacedDigit().strikethrough(!slot.open)
                                .foregroundStyle(on ? Color.rickOnAccent : Color.rickTextPrimary)
                                .frame(maxWidth: .infinity).padding(.vertical, RickSpacing.sm)
                                .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(on ? Color.rickAccent : Color.rickSurface))
                                .overlay(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).strokeBorder(on ? Color.rickAccent : Color.rickStroke, lineWidth: 1))
                                .opacity(slot.open ? 1 : RickOpacity.disabled)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!slot.open)
                        .accessibilityLabel(slot.open ? slot.time : "\(slot.time), taken")
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                if zone { Text("Times in your time zone (\(TimeZone.current.abbreviation() ?? TimeZone.current.identifier))").font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
        }
    }
}
