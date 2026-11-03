import RCore
import SwiftUI

/// The look of the generative cards. Every value is the notch theme's own, so a card part sits with the parts around it.
enum CardSpace {
    static let xs: CGFloat = 4, sm: CGFloat = 8, md: CGFloat = 12, lg: CGFloat = 16
}

enum CardRadius {
    static let control = RickRadius.control, card = RickRadius.card
}

enum CardFont {
    static let title = Font.rickRowEmphasis, body = Font.rickBody, row = Font.rickRow, caption = Font.rickCaption, footnote = Font.rickFootnote, mono = Font.rickMono
}

enum CardColor {
    static let surface = Color.rickSurface, stroke = Color.rickStroke
    static let textPrimary = Color.rickTextPrimary, textSecondary = Color.rickTextSecondary, textTertiary = Color.rickTextTertiary
    static let success = Color.rickSuccess, warning = Color.rickWarning, error = Color.rickError, accent = Color.rickAccent
}

extension WidgetNode.Tone {
    var color: Color {
        switch self {
        case .neutral: CardColor.textSecondary
        case .success: CardColor.success
        case .warning: CardColor.warning
        case .error: CardColor.error
        case .accent: CardColor.accent
        }
    }
}

extension WidgetNode.Status {
    var tone: WidgetNode.Tone {
        switch self {
        case .pending: .neutral
        case .current: .accent
        case .complete: .success
        case .failed: .error
        }
    }
}

extension View {
    /// The tile every card-level part sits on, the same surface as a `card` part.
    func cardSurface() -> some View {
        padding(CardSpace.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: CardRadius.card, style: .continuous).fill(CardColor.surface).strokeBorder(CardColor.stroke, lineWidth: 1))
    }
}
