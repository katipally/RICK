import RBrowser
import RDesign
import RLink
import SwiftUI

/// Rick's browser under the reply that used it, on whichever device ran that reply. This iPhone's browser shows its own page and opens the browser sheet;
/// the Mac's comes as stills over the direct link, keeps its last still while the Mac is out of reach, and opens the viewer on it. Nothing shows once no page is open.
struct BrowserCard: View {
    let onPhone: Bool
    /// The reply that browsed is still being written.
    let working: Bool
    @Environment(AppModel.self) private var app

    var body: some View {
        if onPhone {
            if let browser = app.browser?.browser, browser.activity != nil { PhoneContent(browser: browser, working: working) }
        } else {
            MacContent(working: working)
        }
    }

    private struct PhoneContent: View {
        let browser: WebKitBrowser
        let working: Bool
        @Environment(AppModel.self) private var app
        @Environment(\.displayScale) private var displayScale
        @State private var thumbnail: CGImage?
        @State private var width: CGFloat = 0

        var body: some View {
            let activity = browser.activity
            let state: (title: LocalizedStringKey, tone: RickTone) = activity?.holder == .person ? ("Your turn", .warning) : working || activity?.busy == true ? ("Working", .accent) : ("Done", .success)
            Frame(place: "iPhone", state: state, title: activity?.title, image: thumbnail, open: { app.sheet = .browser })
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .task(id: width == 0) {
                    guard width > 0 else { return }
                    while !Task.isCancelled {
                        if let now = browser.activity, now.busy || now.holder == .person || thumbnail == nil {
                            thumbnail = await browser.preview(maxDimension: Int(width * displayScale))
                        }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
        }
    }

    /// Shows while the reply that browsed is written, then while the Mac has a page open or is out of reach, and asks the Mac for a still every few seconds only while it shows.
    private struct MacContent: View {
        let working: Bool
        @Environment(AppModel.self) private var app
        @Environment(\.displayScale) private var displayScale
        @State private var width: CGFloat = 0

        private static let poll = Duration.seconds(3)

        var body: some View {
            let viewer = app.viewer
            if working || viewer.browserStill != nil || !viewer.linkUp {
                Frame(place: "Mac", state: nil, title: viewer.browserStill?.title, image: viewer.browserStill?.image, unreachable: viewer.unreachable, open: { app.watch(.browser) })
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if $0 > 0 { width = $0 } }
                    .task(id: viewer.linkUp ? viewer.wakes : -1) {
                        while viewer.linkUp, !Task.isCancelled {
                            viewer.requestStill(of: nil, target: .browser, longSide: width > 0 ? width : RickSize.sheetMax, scale: displayScale)
                            try? await Task.sleep(for: Self.poll)
                        }
                    }
            }
        }
    }

    /// The card itself, in the thread's card style: where the browser runs, the page, its picture and the way in.
    private struct Frame: View {
        let place: LocalizedStringKey
        let state: (title: LocalizedStringKey, tone: RickTone)?
        let title: String?
        let image: CGImage?
        var unreachable: LocalizedStringKey?
        let open: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.sm) { label; Spacer(minLength: RickSpacing.sm); stateLabel }
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) { label; stateLabel }
                }
                Text(verbatim: title.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Rick's browser"))
                    .font(.rickRowEmphasis)
                    .foregroundStyle(Color.rickTextPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .aspectRatio(min(max(CGFloat(image.width) / CGFloat(image.height), 0.75), 2), contentMode: .fit)
                        .background(Color.rickWell)
                        .clipShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
                        .accessibilityLabel(Text("Latest view of the page Rick has open"))
                }
                Button(action: open) {
                    Label("Open browser", systemImage: "safari").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.secondary))
                .disabled(unreachable != nil)
                if let unreachable { Text(unreachable).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
            .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
            .accessibilityElement(children: .contain)
        }

        private var label: some View {
            Label { Text("Browser") + Text(verbatim: " · ") + Text(place) } icon: { Image(systemName: "globe") }
                .font(.rickCaptionMedium)
                .textCase(.uppercase)
                .foregroundStyle(Color.rickTextTertiary)
        }

        @ViewBuilder private var stateLabel: some View {
            if let state { Text(state.title).font(.rickCaptionMedium).foregroundStyle(state.tone.color) }
        }
    }
}
