import MarkdownUI
import SwiftUI

extension MarkdownUI.Theme {
    /// Compact dark theme tuned for the notch's narrow width.
    @MainActor
    static var rick: MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(.rickTextPrimary)
                FontSize(13)
            }
            .code {
                FontFamilyVariant(.monospaced)
                FontSize(12)
                ForegroundColor(Color(red: 0.85, green: 0.9, blue: 1.0))
                BackgroundColor(.rickSurface)
            }
            .strong { FontWeight(.semibold) }
            .link { ForegroundColor(.rickLink) }
            .heading1 { config in
                config.label
                    .markdownMargin(top: 8, bottom: 4)
                    .markdownTextStyle { FontSize(17); FontWeight(.bold) }
            }
            .heading2 { config in
                config.label
                    .markdownMargin(top: 6, bottom: 3)
                    .markdownTextStyle { FontSize(15); FontWeight(.semibold) }
            }
            .heading3 { config in
                config.label
                    .markdownMargin(top: 4, bottom: 2)
                    .markdownTextStyle { FontSize(14); FontWeight(.semibold) }
            }
            .codeBlock { config in
                // Hugs its longest line up to the offered width, then scrolls.
                let code = config.label
                    .markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(12) }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(RickSpacing.sm)
                ViewThatFits(in: .horizontal) {
                    code
                    ScrollView(.horizontal, showsIndicators: false) { code }
                }
                .background(Color.rickSurface)
                .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                .markdownMargin(top: 6, bottom: 6)
            }
            .paragraph { config in
                config.label
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: NotchMetrics.readingWidth)
                    .relativeLineSpacing(.em(0.28))
                    .markdownMargin(top: 0, bottom: 10)
            }
            .listItem { config in
                config.label.markdownMargin(top: 2, bottom: 2)
            }
            .blockquote { config in
                config.label
                    .padding(.leading, RickSpacing.sm)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.rickSurfaceActive).frame(width: 2)
                    }
            }
    }
}
