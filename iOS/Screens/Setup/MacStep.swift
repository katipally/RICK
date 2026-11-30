import RDesign
import RHome
import RPhone
import RSync
import SwiftUI
import UIKit

/// Whether iCloud and the Mac are reachable, in the words of the Your Mac sheet. Optional: Rick chats, remembers and plans without a Mac.
struct MacStep: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    @State private var checking = false
    @State private var check: SyncModel.MacCheck?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            iCloud
            if let mac = app.work.mac { known(mac) } else { unknown }
        }
        .liveWhilePresented(app.work.mac != nil, work: app.work)
    }

    private var iCloud: some View {
        let look = app.sync.look
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "iCloud")
            Label { Text(verbatim: look.title) } icon: { Image(systemName: look.symbol) }
                .font(.rickRow)
                .foregroundStyle(look.tone.color)
            if app.sync.status == .unavailable(.noAccount), let url = URL(string: UIApplication.openSettingsURLString) {
                Button { openURL(url) } label: { Text("Open iOS Settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
            }
        }
    }

    private func known(_ mac: MacPresenceView) -> some View {
        let look = mac.look
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Your Mac")
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(verbatim: mac.name).font(.rickTitle).foregroundStyle(Color.rickTextPrimary)
                Label { Text(verbatim: look.title) } icon: { Image(systemName: look.symbol) }.font(.rickCaption).foregroundStyle(look.tone.color)
            }
            .rickCard(.tile)
            .accessibilityElement(children: .combine)
            Text("Rick can use it for desktop work while you ask from here. If it stops answering, check that Take work from my iPhone is still on, in Rick on your Mac under Settings, Connections, iPhone.")
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
        }
    }

    private var unknown: some View {
        let label: LocalizedStringKey = checking ? "Checking" : check != nil ? "Check again" : "Connect to Mac"
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Your Mac")
            Image(systemName: "macbook").font(.rickIcon).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
            Text("No Mac yet").font(.rickTitle).foregroundStyle(Color.rickTextPrimary)
            Text("On your Mac, open Rick, go to Settings, Connections, iPhone, and turn on Take work from my iPhone. Use the same iCloud account on both.")
                .font(.rickBody)
                .foregroundStyle(Color.rickTextSecondary)
            Button { connect() } label: {
                HStack(spacing: RickSpacing.xs) {
                    if checking { ProgressView().tint(Color.rickOnAccent) }
                    Text(label)
                }
                .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.primary))
            .disabled(checking || app.sync.isUnavailable)
            switch check {
            case .unanswered: SheetFailure(text: String(localized: "iCloud did not answer. Check your connection and try again."))
            case .blocked(let account): Text(verbatim: account.explanation).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            case .usable:
                Text("iCloud is working here, but no Mac answered. Check that Take work from my iPhone is on and that both use the same iCloud account.")
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
            case nil: EmptyView()
            }
            Text("Rick still chats, remembers and plans here without one.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private func connect() {
        guard !checking else { return }
        checking = true
        check = nil
        Task {
            check = await app.sync.checkMac()
            checking = false
        }
    }
}
