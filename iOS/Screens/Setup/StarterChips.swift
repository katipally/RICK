import RDesign
import SwiftUI

/// Messages worth sending to a new Rick, which setup and an empty thread both offer.
enum StarterPrompts {
    static var all: [String] {
        [
            String(localized: "What can you help me with on my iPhone?"),
            String(localized: "What can you do on my Mac while I am away from it?"),
            String(localized: "Teach me something interesting in two sentences."),
        ]
    }
}

/// One tappable line per prompt, full width so a long translation or large text wraps instead of being cut.
struct StarterChips: View {
    var prompts = StarterPrompts.all
    let send: (String) -> Void

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            ForEach(prompts, id: \.self) { prompt in
                Button { send(prompt) } label: {
                    Text(verbatim: prompt)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget, alignment: .leading)
                }
                .buttonStyle(.rick(.secondary))
            }
        }
    }
}
