import SwiftUI

/// One thing worth knowing, in a setup list: a glyph, a short title and a line of detail. The glyph column grows with text size so the words never sit against it.
/// Its keys look up the main bundle's strings, where the app's callers keep them.
public struct RickFact: View {
    private let symbol: String
    private let title: LocalizedStringKey
    private let detail: LocalizedStringKey
    @ScaledMetric(relativeTo: .title3) private var glyphColumn = RickSize.notchTab.width

    public init(symbol: String, title: LocalizedStringKey, detail: LocalizedStringKey) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
    }

    public var body: some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            Image(systemName: symbol).font(.rickTabGlyph).foregroundStyle(Color.rickAccent).frame(width: glyphColumn).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(title).font(.rickRow).foregroundStyle(Color.rickTextPrimary)
                Text(detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
