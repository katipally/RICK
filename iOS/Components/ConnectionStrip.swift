import RDesign
import RSync
import SwiftUI

/// A thin line above the composer while iCloud cannot be reached ("Offline") and for as long as it takes to catch up after ("Reconnecting"). Nothing shows while all is well.
/// Its own view, so a status change redraws this and not the composer.
struct ConnectionStrip: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The last status was offline, so a sync that follows is a reconnect and not an ordinary one.
    @State private var wasOffline = false

    var body: some View {
        let status = app.sync.status
        let line: LocalizedStringKey? = status == .offline ? "Offline. Messages wait until you are back." : wasOffline && status == .syncing ? "Reconnecting…" : nil
        Group {
            if let line {
                HStack(spacing: RickSpacing.xs) {
                    if status == .offline { Image(systemName: "wifi.slash").accessibilityHidden(true) } else { ProgressView().controlSize(.mini) }
                    Text(line)
                }
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextSecondary)
                .padding(.horizontal, RickSpacing.md)
                .padding(.vertical, RickSpacing.xxs)
                .background(Color.rickSurface, in: Capsule())
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                .accessibilityElement(children: .combine)
            }
        }
        .rickAnimation(.morph, value: line == nil)
        .onChange(of: status) { _, new in
            let reconnecting = new == .offline || (new == .syncing && wasOffline)
            if reconnecting != wasOffline { wasOffline = reconnecting }
        }
    }
}
