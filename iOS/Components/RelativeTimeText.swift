import RDesign
import SwiftUI

/// A row's age: "22 min. ago" and "yesterday" while recent, then the weekday ("Tue") for the last week, then the date ("Nov 19").
/// The recent wording keeps itself current and wakes only when it would change; the weekday and the date are fixed text, so older rows cost nothing.
struct RelativeTimeText: View {
    let date: Date

    private static let relativeSpan: TimeInterval = 2 * 24 * 60 * 60
    private static let weekdaySpan: TimeInterval = 7 * 24 * 60 * 60

    var body: some View {
        let age = Date.now.timeIntervalSince(date)
        if age < Self.relativeSpan {
            RelativeTime(date, tapToReveal: false)
        } else {
            let style = RelativeTimeStyle.standard
            let format: Date.FormatStyle = age < Self.weekdaySpan ? .dateTime.weekday(.abbreviated) : .dateTime.month(.abbreviated).day()
            Text(date, format: format)
                .font(style.font)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(style.label)
        }
    }
}
