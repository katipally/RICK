import RCore
import RDesign
import SwiftUI

/// Above the composer while a reply is chosen: who is being answered and a line of what they said, with a way out.
struct ReplyChip: View {
    let quote: ReplyQuote
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: RickSpacing.sm) {
            Capsule().fill(Color.rickAccent).frame(width: RickSize.rule + RickSize.hairline)
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(quote.fromRick ? "Replying to Rick" : "Replying to you")
                    .font(.rickCaptionMedium)
                    .foregroundStyle(Color.rickAccent)
                Text(QuotePreview.text(quote.text))
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.rickRowEmphasis)
                    .foregroundStyle(Color.rickTextTertiary)
                    .frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel reply")
        }
        .padding(.leading, RickSpacing.md)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.attach, style: .continuous))
    }
}

/// A card above the person's message that replied to another: who said it and a short quote. Tapping it scrolls to the original, if it is loaded.
struct QuoteHeader: View {
    let quote: ReplyQuote
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.xs) {
                Capsule().fill(Color.rickAccent).frame(width: RickSize.rule)
                VStack(alignment: .leading, spacing: 0) {
                    Text(quote.fromRick ? "Rick" : "You").font(.rickGlyph).foregroundStyle(Color.rickAccent)
                    Text(QuotePreview.text(quote.text, lines: 2)).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2)
                }
                .multilineTextAlignment(.leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(RickSpacing.sm)
            .background(Color.rickAccent.opacity(RickOpacity.wash), in: RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
            .contentShape(Rectangle())
            .frame(maxWidth: RickSize.sheetMin, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("In reply to \(quote.fromRick ? "Rick" : "you"): \(QuotePreview.text(quote.text, lines: 2))"))
        .accessibilityHint(Text("Scrolls to the message"))
    }
}
