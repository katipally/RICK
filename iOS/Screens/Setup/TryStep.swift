import RDesign
import SwiftUI

/// A few messages to start with. One tap sends it to the main chat, where the answer waits when setup closes.
struct TryStep: View {
    @Binding var sent: Bool
    let chooseModel: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if app.settings.canRunTurn {
                VStack(alignment: .leading, spacing: RickSpacing.sm) {
                    RickSectionHeader(title: "Your first message")
                    StarterChips { prompt in
                        guard !sent else { return }
                        sent = true
                        Task { await app.thread.send(prompt, media: []) }
                    }
                    .disabled(sent)
                }
                if sent {
                    Label("Sent. Rick is answering in your main chat.", systemImage: RickTone.success.symbol)
                        .font(.rickRowEmphasis)
                        .foregroundStyle(Color.rickSuccess)
                }
            } else {
                VStack(alignment: .leading, spacing: RickSpacing.sm) {
                    Label("Rick needs a model and its key before it can answer.", systemImage: RickTone.warning.symbol)
                        .font(.rickCaption)
                        .foregroundStyle(Color.rickWarning)
                    Button(action: chooseModel) { Text("Choose a model").frame(minHeight: RickSize.hitTarget) }.buttonStyle(.rick(.secondary))
                }
            }
        }
    }
}
