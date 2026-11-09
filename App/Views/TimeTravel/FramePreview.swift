import SwiftUI

/// The picture at the cursor. While the next one decodes the last stays up, dimmed; a frame whose file is gone shows the text Rick read from it.
struct FramePreview: View {
    let model: TimelineModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous).fill(Color.rickWell)
            if let image = model.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .opacity(model.picture == .loading ? RickOpacity.dimmed : 1)
            }
            overlay
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous).strokeBorder(Color.rickStroke))
        .rickAnimation(.reveal, value: model.picture)
    }

    @ViewBuilder private var overlay: some View {
        switch model.picture {
        case .loading:
            if model.image == nil { ProgressView().controlSize(.small) }
        case .ready:
            EmptyView()
        case .missing, .unreadable:
            VStack(spacing: RickSpacing.xs) {
                Label(model.picture == .missing ? "Image no longer stored" : "Couldn’t read this image", systemImage: "photo.badge.exclamationmark")
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextSecondary)
                if let text = model.loadedDetail?.text, !text.isEmpty {
                    ScrollView { Text(text).font(.rickMono).foregroundStyle(Color.rickTextTertiary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .scrollBounceBehavior(.basedOnSize)
                        .rickScrollEdges()
                }
            }
            .padding(RickSpacing.md)
        }
    }
}
