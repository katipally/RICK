import SwiftUI

/// Under the newest reply: each lasting fact Rick noticed in your words, or a change to one it keeps (an update, a merge, or a fact no longer true), with Yes to make it and No to drop it.
struct MemorySuggestionChips: View {
    let suggester: MemorySuggester

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            ForEach(suggester.suggestions) { suggestion in
                let archives = suggestion.fact.isEmpty
                let title: LocalizedStringKey = archives ? "No longer true: \(suggestion.about ?? "")?"
                    : suggestion.replacing != nil || !suggestion.archives.isEmpty ? "Update memory: \(suggestion.fact)?" : "Remember: \(suggestion.fact)?"
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Label(title, systemImage: "brain")
                        .symbolRenderingMode(.hierarchical)
                        .font(.rickFootnote)
                        .foregroundStyle(Color.rickTextSecondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Yes") { suggester.accept(suggestion) }
                        .buttonStyle(.rick(.secondary, size: .compact))
                        .accessibilityLabel(archives ? Text("Archive this") : Text("Remember this"))
                    Button("No") { suggester.decline(suggestion) }
                        .buttonStyle(.rick(.ghost, size: .compact))
                        .accessibilityLabel(archives ? Text("Keep this") : Text("Don’t remember this"))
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
