import RBrowser
import RDesign
import SwiftUI

/// Rick's browser in the chat, under the reply that browsed: the page, who has it, a live thumbnail and the way into the browser window.
/// It draws nothing once no page is open. The thumbnail is redrawn about once a second while the page may be changing and the card is on screen.
struct BrowserCard: View {
    let browser: any BrowserPreviewing
    /// The turn that browsed is still running.
    let working: Bool
    let open: () -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.rickContentHidden) private var hidden
    @State private var thumbnail: CGImage?
    @State private var width: CGFloat = 0

    var body: some View {
        if let activity = browser.activity {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                header(activity)
                if let thumbnail {
                    Image(decorative: thumbnail, scale: displayScale)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .aspectRatio(min(max(CGFloat(thumbnail.width) / CGFloat(thumbnail.height), 0.75), 2), contentMode: .fit)
                        .background(Color.rickWell)
                        .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                        .accessibilityLabel(Text("Live view of the page Rick has open"))
                }
                Button(action: open) { Text("Open browser").frame(maxWidth: .infinity) }
                    .buttonStyle(.rick(.secondary))
            }
            .rickCard(.tile)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .accessibilityElement(children: .contain)
            .task(id: hidden || width == 0) {
                guard !hidden, width > 0 else { return }
                while !Task.isCancelled {
                    if let now = browser.activity, now.busy || now.holder == .person || thumbnail == nil {
                        thumbnail = await browser.preview(maxDimension: Int(width * displayScale))
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private func header(_ activity: BrowserActivity) -> some View {
        let (state, tone): (LocalizedStringKey, RickTone) = activity.holder == .person ? ("Your turn", .warning) : working || activity.busy ? ("Working", .accent) : ("Done", .success)
        return HStack(spacing: RickSpacing.sm) {
            Image(systemName: "globe").font(.rickRow).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(verbatim: activity.title.isEmpty ? String(localized: "Rick's browser") : activity.title).font(.rickRowEmphasis)
                if let host = activity.url?.host(percentEncoded: false) {
                    Text(verbatim: host).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.tail)
            Spacer(minLength: RickSpacing.sm)
            Text(state).font(.rickCaptionMedium).foregroundStyle(tone.color)
            Label("Mac", systemImage: "macbook")
                .font(.rickCaptionMedium)
                .foregroundStyle(Color.rickTextSecondary)
                .padding(.horizontal, RickSpacing.sm)
                .padding(.vertical, RickSpacing.hair)
                .background(Color.rickWell, in: Capsule())
                .fixedSize()
                .accessibilityLabel(Text("On your Mac"))
        }
    }
}
