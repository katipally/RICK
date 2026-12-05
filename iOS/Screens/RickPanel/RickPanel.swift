import RDesign
import RPhone
import RSync
import SwiftUI

/// Rick's side of the page card: who Rick is and what he is doing, then the three places that are about Rick and not about a chat.
/// Rows push their page inside the panel, with its own back button. The header's Mac line raises Your Mac, which offers View screen.
struct RickPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var app = app
        let inSheet = app.sheet == .rickPanel
        NavigationStack(path: $app.panelPath) {
            root
                .toolbar(inSheet ? .visible : .hidden, for: .navigationBar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { if inSheet { ToolbarItem(placement: .topBarTrailing) { Button("Close", role: .close) { dismiss() } } } }
                .navigationDestination(for: AppModel.PanelPage.self) { page in
                    switch page {
                    case .activity: ActivityScreen()
                    case .memory: MemoryScreen()
                    case .lessons: LessonsScreen()
                    case .settings: SettingsScreen()
                    case .whatRickCanSee: WhatRickCanSeeScreen()
                    }
                }
        }
        .sensoryFeedback(RickHaptic.push, trigger: app.panelPath.count)
    }

    // MARK: root

    private var root: some View {
        List {
            PanelHeader().listRowBackground(Color.clear).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: RickSpacing.lg, leading: RickSpacing.lg, bottom: RickSpacing.sm, trailing: RickSpacing.lg))
            Section {
                activity
                memory
                settings
            }
            .listRowBackground(Color.rickSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: rows

    private var activity: some View {
        let needsYou = app.activity.groups.needsYou
        return NavigationLink(value: AppModel.PanelPage.activity) {
            PanelRow(title: "Activity", symbol: "checklist", detail: needsYou.isEmpty ? nil : String(localized: "\(needsYou.count) needs you"), detailTone: .warning)
        }
        .contextMenu {
            if let first = needsYou.first {
                Button("Open what needs you", systemImage: "exclamationmark.circle") { app.choose { open(first) } }
            }
        }
    }

    private var memory: some View {
        NavigationLink(value: AppModel.PanelPage.memory) { PanelRow(title: "Memory", symbol: "brain.head.profile") }
            .contextMenu {
                Button("Search memory", systemImage: "magnifyingglass") { app.choose { open(.memory, memory: .search) } }
                Button("Add a fact", systemImage: "plus") { app.choose { open(.memory, memory: .add) } }
            }
    }

    private var settings: some View {
        NavigationLink(value: AppModel.PanelPage.settings) { PanelRow(title: "Settings", symbol: "gearshape") }
            .contextMenu {
                Button("Model", systemImage: "cpu") { app.choose { open(.settings, section: .model) } }
                Button("Appearance", systemImage: "paintbrush") { app.choose { open(.settings, section: .appearance) } }
                Button("Devices and sync", systemImage: "iphone.and.arrow.forward") { app.choose { open(.settings, section: .devices) } }
            }
    }

    /// Pushes a page with what it should do on arrival. The root is replaced so a menu choice never stacks a page on top of itself.
    private func open(_ page: AppModel.PanelPage, memory: AppModel.MemoryIntent? = nil, section: AppModel.SettingsSection? = nil) {
        app.memoryIntent = memory
        app.settingsSection = section
        app.panelPath = [page]
    }

    /// A task or a request opens its sheet; a reminder that went off is answered on the Activity page.
    private func open(_ item: ActivityModel.Item) {
        if let task = item.task { app.present(.macWork(task.id)) }
        else if let approval = item.approval { app.present(.approval(approval.id)) }
        else { app.panelPath = [.activity] }
    }
}

/// Rick's mark, name and the line under it: what he is doing, or else how the Mac is. A tap raises Your Mac, where its screen can be viewed.
private struct PanelHeader: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let thread = app.thread
        Button { app.present(.yourMac) } label: {
            HStack(spacing: RickSpacing.md) {
                RickMarkView(state: thread.markState, size: RickSize.pillMark).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text("Rick").font(.rickDisplay).foregroundStyle(Color.rickTextPrimary).accessibilityAddTraits(.isHeader)
                    if let status {
                        Text(verbatim: status.text).font(.rickCaption).foregroundStyle(status.tone?.color ?? Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Shows your Mac and its screen"))
    }

    private var status: (text: String, tone: RickTone?)? {
        if let status = app.thread.statusLine { return (status, app.thread.statusTone) }
        if app.sync.status == .offline { return (String(localized: "Offline"), nil) }
        guard let mac = app.work.mac else { return (String(localized: "No Mac yet"), nil) }
        guard mac.holding, let reason = mac.holdReason, let until = mac.holdUntil, until > .now else { return ("\(mac.name): \(mac.look.title)", mac.look.tone) }
        return (String(localized: "\(mac.name): \(mac.look.title), awake for \(reason)"), mac.look.tone)
    }
}

/// A row's icon tile, title and a short detail at the trailing side. At accessibility sizes the detail drops under the title.
private struct PanelRow: View {
    let title: LocalizedStringKey
    let symbol: String
    var detail: String?
    var detailTone: RickTone?
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var tile = RickSize.hitTarget * 0.7

    var body: some View {
        HStack(spacing: RickSpacing.md) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: symbol)
                    .font(.rickGlyph)
                    .foregroundStyle(Color.rickTextPrimary)
                    .frame(width: tile, height: tile)
                    .background(Color.rickSurfaceActive, in: RoundedRectangle(cornerRadius: RickRadius.inset, style: .continuous))
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { titleText; Spacer(minLength: RickSpacing.sm); detailText }
                VStack(alignment: .leading, spacing: RickSpacing.hair) { titleText; detailText }
            }
        }
        .frame(minHeight: RickSize.hitTarget)
        .contentShape(Rectangle())
    }

    private var titleText: some View { Text(title).font(.rickRow).foregroundStyle(Color.rickTextPrimary) }

    @ViewBuilder
    private var detailText: some View {
        if let detail { Text(verbatim: detail).font(.rickCaption).foregroundStyle(detailTone?.color ?? Color.rickTextSecondary) }
    }
}
