import SwiftUI

struct ComposerView: View {
    let model: PhoneModel
    @State private var draft = ""
    @State private var sending = false
    @FocusState private var focused: Bool

    private var blank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask Rick…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.quaternary, in: .rect(cornerRadius: 22, style: .continuous))
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.largeTitle).symbolRenderingMode(.hierarchical)
            }
            .disabled(blank || sending)
            .accessibilityLabel("Send")
        }
    }

    private func send() {
        let goal = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, !sending else { return }
        sending = true
        Task {
            if await model.send(goal) { draft = "" }
            sending = false
        }
    }
}
