import MarkdownUI
import RDesign
import SwiftUI
import UIKit

extension MarkdownUI.Theme {
    /// Rick's replies on the phone. `bodySize` is the body text size at the current Dynamic Type, and every other size is a ratio of it.
    @MainActor static func reply(bodySize: CGFloat) -> MarkdownUI.Theme {
        MarkdownUI.Theme()
            .text {
                ForegroundColor(.rickTextPrimary)
                FontSize(bodySize)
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
                    .markdownMargin(top: RickSpacing.sm, bottom: RickSpacing.xs)
                    .markdownTextStyle { FontSize(.em(1.3)); FontWeight(.bold) }
            }
            .heading2 { config in
                config.label
                    .markdownMargin(top: RickSpacing.xs, bottom: RickSpacing.xs)
                    .markdownTextStyle { FontSize(.em(1.15)); FontWeight(.semibold) }
            }
            .heading3 { config in
                config.label
                    .markdownMargin(top: RickSpacing.xxs, bottom: RickSpacing.xxs)
                    .markdownTextStyle { FontSize(.em(1.08)); FontWeight(.semibold) }
            }
            .codeBlock { ReplyCodeBlock(code: $0.content, label: $0.label) }
            .paragraph { config in
                config.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.2))
                    .markdownMargin(top: 0, bottom: RickSpacing.md)
            }
            .table { config in
                // Cells wrap at their ideal width, so a wide table scrolls sideways instead of becoming one long line.
                let grid = config.label
                    .fixedSize(horizontal: false, vertical: true)
                    .markdownTableBorderStyle(.init(.insideHorizontalBorders, color: .rickStroke))
                    .markdownTableBackgroundStyle(.init { row, _ in row == 0 ? Color.rickSurface : Color.clear })
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                ViewThatFits(in: .horizontal) {
                    grid
                    ScrollView(.horizontal, showsIndicators: false) { grid.fixedSize(horizontal: true, vertical: false) }
                }
                .markdownMargin(top: 0, bottom: RickSpacing.md)
            }
            .tableCell { config in
                config.label
                    .markdownTextStyle { if config.row == 0 { FontWeight(.semibold) } }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(idealWidth: RickSize.sheetMin / 3, maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, RickSpacing.xs)
                    .padding(.horizontal, RickSpacing.sm)
            }
            .listItem { config in
                config.label.markdownMargin(top: RickSpacing.hair, bottom: RickSpacing.hair)
            }
            .blockquote { config in
                config.label
                    .padding(.leading, RickSpacing.sm)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.rickSurfaceActive).frame(width: RickSize.rule)
                    }
            }
    }
}

/// Fills the width offered and scrolls its lines sideways. Copy is always visible, since a touch screen has no hover.
private struct ReplyCodeBlock: View {
    let code: String
    let label: MarkdownUI.CodeBlockConfiguration.Label
    @State private var copied = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            label
                .markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(.em(0.92)) }
                .fixedSize(horizontal: true, vertical: false)
                .padding(RickSpacing.sm)
                .padding(.trailing, RickSize.hitTarget)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.rickSurface)
        .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
        .overlay(alignment: .topTrailing) { copyButton }
        .markdownMargin(top: RickSpacing.xs, bottom: RickSpacing.xs)
    }

    private var copyButton: some View {
        Button {
            UIPasteboard.general.string = code
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.rickFootnote.weight(.semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(Color.rickTextSecondary)
                .frame(width: RickSize.hitTarget, height: RickSize.hitTarget)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(RickHaptic.commit, trigger: copied) { _, now in now }
        .accessibilityLabel(copied ? Text("Copied") : Text("Copy code"))
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(RickTiming.copiedHold))) != nil else { return }
            copied = false
        }
    }
}
