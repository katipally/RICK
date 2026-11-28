import SwiftUI

/// A ring that fills clockwise with `value` from 0 to 1 and shows it as a percent, sized with the text around it.
public struct RickProgressRing: View {
    public var value: Double
    public var tone: RickTone
    @ScaledMetric(relativeTo: .body) private var side = RickSize.hitTarget

    public init(value: Double, tone: RickTone = .accent) { self.value = min(max(value, 0), 1); self.tone = tone }

    public var body: some View {
        ZStack {
            Circle().stroke(Color.rickStroke, lineWidth: RickSize.track)
            Circle().trim(from: 0, to: value)
                .stroke(tone.color, style: StrokeStyle(lineWidth: RickSize.track, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(verbatim: "\(Int((value * 100).rounded()))").font(.rickFootnote).foregroundStyle(Color.rickTextPrimary).minimumScaleFactor(0.6)
        }
        .frame(width: side, height: side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Progress"))
        .accessibilityValue(Text(verbatim: "\(Int((value * 100).rounded()))%"))
    }
}

/// A short label in a tone's wash, such as a deadline.
public struct RickTag: View {
    public var text: String
    public var tone: RickTone

    public init(_ text: String, tone: RickTone = .neutral) { self.text = text; self.tone = tone }

    public var body: some View {
        Text(verbatim: text)
            .font(.rickFootnote)
            .foregroundStyle(tone.color)
            .padding(.horizontal, RickSpacing.xs)
            .padding(.vertical, RickSpacing.hair)
            .background(tone.color.opacity(RickOpacity.wash), in: RoundedRectangle(cornerRadius: RickRadius.chip, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
    }
}
