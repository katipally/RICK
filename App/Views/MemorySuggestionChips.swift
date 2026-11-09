import SwiftUI

/// Under the newest reply: each lasting fact Rick noticed in your words, with Yes to save it and No to drop it.
struct MemorySuggestionChips: View {
    let suggester: MemorySuggester

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            ForEach(suggester.suggestions) { suggestion in
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Label("Remember: \(suggestion.fact)?", systemImage: "brain")
                        .symbolRenderingMode(.hierarchical)
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickTextSecondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Yes") { suggester.accept(suggestion) }
                        .buttonStyle(.rick(.secondary, size: .compact))
                        .accessibilityLabel("Remember this")
                    Button("No") { suggester.decline(suggestion) }
                        .buttonStyle(.rick(.ghost, size: .compact))
                        .accessibilityLabel("Don’t remember this")
                }
                .transition(.opacity)
            }
            if let error = suggester.error {
                Text(error).font(.rickFootnote).foregroundStyle(Color.rickError)
            }
        }
        .rickAnimation(RickMotion.content, value: suggester.suggestions)
    }
}
