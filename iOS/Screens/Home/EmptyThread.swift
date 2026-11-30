import RDesign
import SwiftUI

/// What an empty thread says: the mark, a greeting for the time of day and a few messages to start with, centered at the transcript's width so the lines wrap.
struct EmptyThread: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize

    private var greeting: String {
        switch Calendar.current.component(.hour, from: .now) {
        case 0..<5: String(localized: "Good night.")
        case 5..<12: String(localized: "Good morning.")
        case 12..<17: String(localized: "Good afternoon.")
        default: String(localized: "Good evening.")
        }
    }

    var body: some View {
        VStack(spacing: RickSpacing.lg) {
            VStack(spacing: RickSpacing.md) {
                RickMarkView(state: .idle, size: RickSize.voiceMark)
                    .accessibilityHidden(true)
                VStack(spacing: RickSpacing.xs) {
                    Text(verbatim: greeting)
                        .font(typeSize.isAccessibilitySize ? .rickTitle : .rickGreeting)
                        .foregroundStyle(Color.rickTextPrimary)
                    Text("Ask anything, or start with one of these.")
                        .font(.rickCaption)
                        .foregroundStyle(Color.rickTextSecondary)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            StarterChips { prompt in Task { await app.thread.send(prompt, media: []) } }
        }
        .padding(RickSpacing.xl)
        .frame(maxWidth: RickSize.sheetMax)
    }
}
