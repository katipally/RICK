import RCore
import RDesign
import SwiftUI

/// The first line of a message's Markdown with its inline marks taken off, for a quote that has room for one line.
enum QuotePreview {
    static func text(_ markdown: String) -> String {
        let line = markdown.split(whereSeparator: \.isNewline).first.map(String.init) ?? markdown
        return (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnly))).map { String($0.characters) } ?? line
    }
}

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

/// Above a message that replied to another: who said it and a short quote. Tapping it scrolls to the original, if it is loaded.
struct QuoteHeader: View {
    let quote: ReplyQuote
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.xs) {
                Capsule().fill(Color.rickAccent.opacity(RickOpacity.outline)).frame(width: RickSize.rule)
                VStack(alignment: .leading, spacing: 0) {
                    Text(quote.fromRick ? "Rick" : "You").font(.rickGlyph)
                    Text(QuotePreview.text(quote.text)).font(.rickFootnote).lineLimit(2)
                }
                .foregroundStyle(Color.rickTextSecondary)
                .multilineTextAlignment(.leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: RickSize.sheetMin, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("In reply to \(quote.fromRick ? "Rick" : "you"): \(QuotePreview.text(quote.text))"))
        .accessibilityHint(Text("Scrolls to the message"))
    }
}
