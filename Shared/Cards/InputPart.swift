import RCore
import SwiftUI

/// An input in mode amount: money typed in the viewer's own notation, written as a plain decimal such as `12.50`. Empty means nothing is written.
struct InputPart: View {
    let node: WidgetNode
    @Binding var selection: String?

    @State private var text = ""
    @State private var clamped = false
    @FocusState private var focused: Bool

    private static let ceiling = Decimal(999_999_999_999)

    private var code: String { node.unit ?? "USD" }
    private var limit: Decimal { min(node.max.map { Decimal($0) } ?? Self.ceiling, Self.ceiling) }

    /// What the currency itself allows after the point, such as 0 for JPY and 3 for KWD.
    private var digits: Int {
        let format = NumberFormatter()
        format.numberStyle = .currency
        format.currencyCode = code
        return format.maximumFractionDigits
    }

    private var amount: Decimal? { Self.parse(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let label = node.text, !label.isEmpty { Text(label).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary) }
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Text(code).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary)
                TextField(node.text ?? "Amount", text: $text, prompt: Text(Decimal(0).formatted(.number.precision(.fractionLength(digits)))))
                    .textFieldStyle(.plain)
                    .font(Font.rickRowEmphasis.monospacedDigit())
                    .focused($focused)
                    .onChange(of: text) { _, _ in commit() }
            }
            .padding(.horizontal, RickSpacing.md).padding(.vertical, RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickSurface).strokeBorder(focused ? Color.rickAccent : Color.rickStroke, lineWidth: RickSize.hairline))
            if clamped {
                Text("The most is \(limit.formatted(.currency(code: code))).").font(Font.rickCaption).foregroundStyle(Color.rickWarning)
            } else if let amount {
                Text(amount.formatted(.currency(code: code))).font(Font.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
            }
        }
        .rickCard(.tile)
        .onAppear { if text.isEmpty, let selection, let value = Decimal(string: selection, locale: Locale(identifier: "en_US")) { text = value.formatted(.number.precision(.fractionLength(digits)).grouping(.never)) } }
    }

    private func commit() {
        guard let amount else { selection = nil; clamped = false; return }
        let kept = min(amount, limit)
        clamped = amount > limit
        if clamped { text = kept.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never)) }
        selection = WidgetValue.amount(kept, fractionDigits: digits)
    }

    /// Reads "1,234.50", "1.234,50", "12,5" and "12.5". With two kinds of mark the last is the decimal point. A mark repeated, or a single mark the locale groups with and followed by exactly three digits, is treated as grouping.
    nonisolated static func parse(_ raw: String) -> Decimal? {
        let typed = raw.filter { $0.isASCII && ($0.isNumber || $0 == "." || $0 == ",") }
        guard typed.contains(where: \.isNumber) else { return nil }
        var point: Character?
        if let mark = typed.last(where: { $0 == "." || $0 == "," }) {
            let marks = typed.filter { $0 == "." || $0 == "," }
            let grouping = !marks.contains { $0 != mark } && (marks.count > 1 || (mark == Locale.current.groupingSeparator?.first && typed.split(separator: mark, omittingEmptySubsequences: false).last?.count == 3))
            if !grouping { point = mark }
        }
        let plain = typed.compactMap { $0.isNumber ? String($0) : $0 == point ? "." : nil }.joined()
        return Decimal(string: plain.hasPrefix(".") ? "0" + plain : plain, locale: Locale(identifier: "en_US"))
    }
}
