import RDesign
import SwiftUI

/// The compose sheet: what is being shared, a question for Rick, and where it goes. Everything wraps and scrolls, so it holds at any text size and in any sheet height.
struct ShareView: View {
    @Bindable var model: ShareModel
    let finish: (Bool) -> Void
    @State private var failedToSend = false
    @ScaledMetric(relativeTo: .body) private var tile = RickSize.hitTarget * 1.5

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RickSpacing.lg) {
                    pieces
                    TextField("Ask Rick about this", text: $model.note, axis: .vertical)
                        .font(.rickBody)
                        .lineLimit(1...6)
                        .padding(RickSpacing.md)
                        .frame(minHeight: RickSize.hitTarget)
                        .background(Color.rickWell, in: RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
                    destination
                    if let failure = model.failure { Text(failure).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
                    if failedToSend { Text("Could not save this. Try again.").font(.rickFootnote).foregroundStyle(Color.rickError) }
                    Text("Rick adds it to your chat the next time you open the app.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
                .padding(RickSpacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Rick")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { finish(false) } }
                ToolbarItem(placement: .confirmationAction) { Button("Send", action: send).disabled(!model.canSend) }
            }
        }
    }

    @ViewBuilder
    private var pieces: some View {
        if model.loading {
            ProgressView().frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        } else {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                ForEach(model.pieces) { piece in
                    HStack(alignment: .top, spacing: RickSpacing.md) {
                        if let thumbnail = piece.thumbnail {
                            Image(uiImage: thumbnail).resizable().scaledToFill().frame(width: tile, height: tile).clipShape(RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous)).accessibilityHidden(true)
                        } else {
                            Image(systemName: symbol(piece.kind)).foregroundStyle(Color.rickTextSecondary).frame(minWidth: RickSize.rowIcon).accessibilityHidden(true)
                        }
                        Text(verbatim: piece.title).font(.rickCaption).foregroundStyle(Color.rickTextPrimary).lineLimit(4)
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(RickSpacing.md)
            .background(Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
        }
    }

    @ViewBuilder
    private var destination: some View {
        if model.canHandToMac, let mac = model.macName {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Picker("Where to", selection: $model.destination) {
                    Text("Send to chat").tag(ShareInbox.Destination.chat)
                    Text("Hand to Mac").tag(ShareInbox.Destination.mac)
                }
                .pickerStyle(.segmented)
                if model.destination == .mac { Text("Rick asks \(mac) to work on it and reports back in the chat.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
            }
        }
    }

    private func symbol(_ kind: ShareModel.Piece.Kind) -> String {
        switch kind {
        case .link: "link"
        case .text: "text.alignleft"
        case .image: "photo"
        case .video: "video"
        case .file: "doc"
        }
    }

    private func send() {
        do {
            try model.send()
            finish(true)
        } catch {
            failedToSend = true
        }
    }
}
