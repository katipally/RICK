import RDesign
import SwiftUI

/// What an empty thread says: the mark and one line, centered at the transcript's width so the line wraps.
struct EmptyThread: View {
    var body: some View {
        VStack(spacing: RickSpacing.md) {
            RickMarkView(state: .idle, size: RickSize.voiceMark)
                .accessibilityHidden(true)
            Text("Ask me anything.")
                .font(.rickTitle)
                .foregroundStyle(Color.rickTextSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(RickSpacing.xl)
        .frame(maxWidth: RickSize.sheetMin)
        .accessibilityElement(children: .combine)
    }
}
