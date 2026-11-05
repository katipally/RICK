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
            .codeBlock { RickCodeBlock(code: $0.content, label: $0.label) }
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

/// Hugs its longest line up to the offered width, then scrolls with a fade at the edge that still has more. Copy shows on hover or keyboard focus.
private struct RickCodeBlock: View {
    let code: String
    let label: MarkdownUI.CodeBlockConfiguration.Label
    @State private var hovering = false
    @State private var copied = false
    @State private var moreToRight = false
    @FocusState private var focused: Bool

    var body: some View {
        let text = label
            .markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(.em(0.92)) }
            .fixedSize(horizontal: true, vertical: false)
            .padding(RickSpacing.sm)
        ViewThatFits(in: .horizontal) {
            text
            ScrollView(.horizontal, showsIndicators: false) { text }
                .onScrollGeometryChange(for: Bool.self) { $0.contentSize.width - $0.contentOffset.x - $0.containerSize.width > 1 } action: { _, more in
                    moreToRight = more
                }
                .overlay(alignment: .trailing) {
                    LinearGradient(colors: [.rickSurface.opacity(0), .rickSurface], startPoint: .leading, endPoint: .trailing)
                        .frame(width: RickSpacing.xl)
                        .opacity(moreToRight ? 1 : 0)
                        .rickAnimation(.snap, value: moreToRight)
                        .allowsHitTesting(false)
                }
        }
        .background(Color.rickSurface)
        .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
        .overlay(alignment: .topTrailing) { copyButton }
        .onHover { hovering = $0 }
        .markdownMargin(top: 6, bottom: 6)
    }

    private var copyButton: some View {
        let shown = hovering || focused || copied
        let symbol = copied ? "checkmark" : "doc.on.doc"
        return Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            copied = true
        } label: {
            Image(systemName: symbol)
                .font(.rickFootnote.weight(.semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(Color.rickTextSecondary)
                .padding(RickSpacing.xs)
                .background(Color.rickSurfaceActive, in: RoundedRectangle(cornerRadius: RickRadius.chip, style: .continuous))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .padding(RickSpacing.xs)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .rickAnimation(.snap, value: shown)
        .rickAnimation(.snap, value: symbol)
        .help("Copy code")
        .accessibilityLabel("Copy code")
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            copied = false
        }
    }
}
