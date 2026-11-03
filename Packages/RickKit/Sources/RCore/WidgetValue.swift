import Foundation

/// How an input's value is written into the press message, so a card reads the same on every device and locale.
public enum WidgetValue {
    private static let locale = Locale(identifier: "en_US")

    /// Plain digits with a dot, at most 4 decimals, trailing zeros dropped: `3`, `0.3`, `12.3457`.
    public static func number(_ value: Double) -> String {
        let text = value.formatted(.number.precision(.fractionLength(0...4)).grouping(.never).locale(locale))
        return text == "-0" ? "0" : text
    }

    public static func range(_ low: Double, _ high: Double) -> String { number(low) + " to " + number(high) }

    public static func days(_ first: WidgetDates.Day, _ last: WidgetDates.Day) -> String { first.text + " to " + last.text }

    /// An amount with a dot and no grouping, such as `12.50`. `fractionDigits` is the currency's own, 2 for most.
    public static func amount(_ value: Decimal, fractionDigits: Int = 2) -> String {
        value.formatted(.number.precision(.fractionLength(fractionDigits)).rounded(rule: .toNearestOrAwayFromZero).grouping(.never).locale(locale))
    }

    /// One line, at most `limit` characters. Without a newline a value cannot start the card's data marker, so typed text never passes as it.
    public static func clean(_ text: String, limit: Int = WidgetLimits.valueChars) -> String {
        String(text.components(separatedBy: .newlines).joined(separator: " ").prefix(limit))
    }
}
