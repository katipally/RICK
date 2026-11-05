import AppKit
import MarkdownUI
import SwiftUI

extension MarkdownUI.Theme {
    /// Compact theme tuned for the notch's narrow width. Sizes are the body size and fixed ratios of it, so it follows the text size.
    @MainActor
    static let rick = makeRick()

    @MainActor
    private static func makeRick() -> MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(.rickTextPrimary)
                FontSize(NSFont.rickBody.pointSize)
            }
            .code {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.92))
                ForegroundColor(.rickCodeText)
                BackgroundColor(.rickSurface)
            }
            .strong { FontWeight(.semibold) }
            .link { ForegroundColor(.rickLink) }
            .heading1 { config in
                config.label
                    .markdownMargin(top: 8, bottom: 6)
                    .markdownTextStyle { FontSize(.em(1.3)); FontWeight(.bold) }
            }
            .heading2 { config in
                config.label
                    .markdownMargin(top: 6, bottom: 5)
                    .markdownTextStyle { FontSize(.em(1.15)); FontWeight(.semibold) }
            }
            .heading3 { config in
                config.label
                    .markdownMargin(top: 4, bottom: 4)
                    .markdownTextStyle { FontSize(.em(1.08)); FontWeight(.semibold) }
            }
            .codeBlock { config in
                // Hugs its longest line up to the offered width, then scrolls.
                let code = config.label
                    .markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(.em(0.92)) }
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
                    .frame(maxWidth: NotchMetrics.readingWidth, alignment: .leading)
                    .relativeLineSpacing(.em(0.28))
                    .markdownMargin(top: 0, bottom: 10)
            }
            .table { config in
                // Cell text wraps at idealWidth, so an oversized table scrolls sideways instead of becoming one long line.
                let grid = config.label
                    .fixedSize(horizontal: false, vertical: true)
                    .markdownTableBorderStyle(.init(.insideHorizontalBorders, color: .rickStroke))
                    .markdownTableBackgroundStyle(.init { row, _ in row == 0 ? Color.rickSurface : Color.clear })
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                ViewThatFits(in: .horizontal) {
                    grid
                    ScrollView(.horizontal, showsIndicators: false) { grid.fixedSize(horizontal: true, vertical: false) }
                }
                .markdownMargin(top: 0, bottom: 10)
            }
            .tableCell { config in
                config.label
                    .markdownTextStyle { if config.row == 0 { FontWeight(.semibold) } }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(idealWidth: NotchMetrics.readingWidth / 3, maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, RickSpacing.xs)
                    .padding(.horizontal, RickSpacing.sm)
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
