import Charts
import RCore
import SwiftUI

/// A headline number with its label, an optional change chip and an optional sparkline.
struct StatPart: View {
    let node: WidgetNode

    private static let currencies = Set(Locale.Currency.isoCurrencies.map(\.identifier))

    private var value: Double { node.value ?? 0 }
    private var unit: String? { node.unit?.trimmingCharacters(in: .whitespaces).nilIfEmpty }
    private var currency: String? { unit.flatMap { Self.currencies.contains($0.uppercased()) && abs(value) < 1e15 ? $0.uppercased() : nil } }
    private var trend: [Double] { (node.points ?? []).map(\.value) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            Text(node.text ?? "").font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary)
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xxs) {
                Text(amount).font(.largeTitle.weight(.semibold)).monospacedDigit().foregroundStyle(Color.rickTextPrimary)
                if currency == nil, let unit { Text(unit).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary) }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            if let delta = node.delta { DeltaChip(delta: delta) }
            if trend.count >= 2 { Sparkline(values: trend, tone: tone) }
        }
        .frame(minWidth: 120, alignment: .leading)
        .rickCard(.tile)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
    }

    private var amount: String {
        guard let currency else { return value.cardNumber }
        return abs(value) >= 10_000 ? value.formatted(.currency(code: currency).notation(.compactName)) : value.formatted(.currency(code: currency))
    }

    private var tone: WidgetNode.Tone { node.delta.map { DeltaChip.tone($0) } ?? .accent }
}

private struct DeltaChip: View {
    let delta: Double

    /// Rounded to a tenth of a percent, so a change that reads 0.0% is neutral rather than an arrow.
    private var percent: Double { (delta * 1000).rounded() / 10 }

    static func tone(_ delta: Double) -> WidgetNode.Tone {
        let shown = (delta * 1000).rounded()
        return shown > 0 ? .success : shown < 0 ? .error : .neutral
    }

    var body: some View {
        let tone = Self.tone(delta)
        let magnitude = abs(percent)
        let text = magnitude > 999 ? ">999%" : (magnitude / 100).formatted(.percent.precision(.fractionLength(0...1)))
        Label(text, systemImage: percent > 0 ? "arrow.up" : percent < 0 ? "arrow.down" : "minus")
            .font(Font.rickCaption.weight(.semibold))
            .foregroundStyle(tone.color)
            .padding(.horizontal, RickSpacing.sm)
            .padding(.vertical, RickSpacing.xxs / 2)
            .background(Capsule().fill(tone.color.opacity(0.15)))
    }
}

private struct Sparkline: View {
    let values: [Double]
    let tone: WidgetNode.Tone

    var body: some View {
        Chart(Array(values.enumerated()), id: \.offset) { index, value in
            LineMark(x: .value("Index", index), y: .value("Value", value))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .foregroundStyle(tone == .neutral ? Color.rickAccent : tone.color)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: .automatic(includesZero: false))
        .frame(height: 36)
        .padding(.top, RickSpacing.xxs)
    }
}

extension Double {
    /// Plain below 10 000, a compact suffix above, and scientific past what a suffix can name.
    var cardNumber: String {
        if abs(self) >= 1e15 { return formatted(.number.notation(.scientific).precision(.significantDigits(1...3))) }
        if abs(self) >= 10_000 { return formatted(.number.notation(.compactName)) }
        return formatted(.number.precision(.fractionLength(0...2)))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
