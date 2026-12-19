import RDesign
import SwiftUI

/// A row's age: "22 min. ago" and "yesterday" while recent, then the weekday ("Tue") for the last week, then the date ("Nov 19").
/// It wakes only when its wording would change, so rows that are old enough to be fixed text cost nothing.
struct RelativeTimeText: View {
    let date: Date
    @Environment(\.locale) private var locale
    @State private var now = Date.now

    var body: some View {
        let age = RickAge(of: date, at: now)
        Text(shown(age))
            .font(.rickCaption)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(Color.rickTextTertiary)
            .accessibilityLabel(spoken(age))
            .task(id: date) {
                while !Task.isCancelled {
                    now = .now
                    guard let wait = RickAge.nextChange(of: date, at: now) else { return }
                    try? await Task.sleep(for: .seconds(wait))
                }
            }
    }

    private func shown(_ age: RickAge) -> String {
        switch age {
        case .now: String(localized: "just now")
        case .relative: relative(.short)
        case .weekday: date.formatted(.dateTime.weekday(.abbreviated).locale(locale))
        case .date: date.formatted(.dateTime.month(.abbreviated).day().locale(locale))
        case .distant: date.formatted(.dateTime.month(.abbreviated).day().year().locale(locale))
        }
    }

    private func spoken(_ age: RickAge) -> String {
        switch age {
        case .now: shown(age)
        case .relative: relative(.full)
        case .weekday, .date, .distant: date.formatted(.dateTime.weekday(.wide).month(.wide).day().year().locale(locale))
        }
    }

    private func relative(_ units: RelativeDateTimeFormatter.UnitsStyle) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = units
        formatter.formattingContext = .beginningOfSentence
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
