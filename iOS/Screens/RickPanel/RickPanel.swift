import RCore
import RDesign
import RPhone
import RSync
import SwiftUI

/// Rick's side of the page card: who Rick is and what he is doing, then the places that are about Rick and not about a chat.
/// Rows that open a page push it inside the panel, with its own back button; the ones that need the whole screen raise a sheet or the viewer.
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
                    case .routines: RoutinesScreen()
                    case .goals: GoalsScreen()
                    case .goal(let id): GoalDetail(id: id)
                    case .memory: MemoryScreen()
                    case .lessons: LessonsScreen()
                    case .settings: SettingsScreen()
                    }
                }
        }
        .sensoryFeedback(RickHaptic.push, trigger: app.panelPath.count)
    }

    // MARK: root

    private var root: some View {
        let pending = app.work.snapshot.approvals.filter { $0.state == .pending }
        return List {
            PanelHeader().listRowBackground(Color.clear).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: RickSpacing.lg, leading: RickSpacing.lg, bottom: RickSpacing.sm, trailing: RickSpacing.lg))
            Section {
                routines
                goals
                memory
                NavigationLink(value: AppModel.PanelPage.lessons) { PanelRow(title: "Lessons", symbol: "lightbulb") }
            }
            .listRowBackground(Color.rickSurface)
            Section {
                yourMac
                viewScreen
            }
            .listRowBackground(Color.rickSurface)
            if let latest = pending.max(by: { $0.createdAt < $1.createdAt }) {
                Section { approvals(latest, count: pending.count) }.listRowBackground(Color.rickSurface)
            }
            Section {
                NavigationLink { WhatRickCanSeeScreen() } label: { PanelRow(title: "What Rick can see", symbol: "eye") }
                settings
            }
            .listRowBackground(Color.rickSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: rows

    private var routines: some View {
        let groups = app.routines.groups
        let needsYou = groups.needsYou.count
        return NavigationLink(value: AppModel.PanelPage.routines) {
            PanelRow(title: "Routines", symbol: "checklist", detail: needsYou > 0 ? String(localized: "\(needsYou) needs you") : nil, detailTone: .warning)
        }
        .contextMenu {
            if let first = groups.needsYou.first {
                Button("Open what needs you", systemImage: "exclamationmark.circle") { app.choose { open(first) } }
            }
            ForEach(groups.scheduled.prefix(Self.menuRoutines)) { routine in
                let toggle: LocalizedStringKey = routine.enabled ? "Pause" : "Resume"
                Menu(routine.name) {
                    Button("Run now", systemImage: "play") { app.choose { Task { await app.routines.runNow(routine.id) } } }
                    Button(toggle, systemImage: routine.enabled ? "pause" : "play.circle") {
                        app.choose { Task { await app.routines.setEnabled(routine.id, !routine.enabled) } }
                    }
                }
            }
        }
    }

    private var goals: some View {
        let active = app.goals.activeCount
        return NavigationLink(value: AppModel.PanelPage.goals) {
            PanelRow(title: "Goals", symbol: "target", detail: active > 0 ? String(localized: "\(active) active") : nil)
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

    /// A menu this long is already a lot to scan.
    private static let menuRoutines = 8

    private func open(_ item: RoutinesModel.Item) {
        if let task = item.task { app.present(.macWork(task.id)) }
        else if let approval = item.approval { app.present(.approval(approval.id)) }
        else if let routine = item.routine { app.present(.routine(routine.id)) }
    }

    private var yourMac: some View {
        let mac = app.work.mac
        let reachable = if case .unavailable = app.sync.status { false } else { true }
        let running = app.work.snapshot.tasks.lazy.filter { !$0.state.isTerminal && $0.state != .requested }.max { $0.updatedAt < $1.updatedAt }
        return Button { app.present(.yourMac) } label: {
            PanelRow(title: "Your Mac", symbol: "macbook", detail: mac?.look.title, detailTone: mac?.look.tone)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("View screen", systemImage: "display") { app.choose { app.watch(.display) } }
                .disabled(app.viewer.unreachable != nil)
            if let mac {
                Toggle("Stay reachable", systemImage: "antenna.radiowaves.left.and.right", isOn: Binding(get: { mac.stayReachable }, set: { on in
                    app.choose { Task { await app.work.setPreference(stayReachable: on, lidAwake: nil) } }
                }))
                .disabled(!reachable)
                Toggle("Keep awake, lid closed", systemImage: "laptopcomputer", isOn: Binding(get: { mac.lidWanted }, set: { on in
                    app.choose { Task { await app.work.setPreference(stayReachable: nil, lidAwake: on) } }
                }))
                .disabled(!reachable || (!mac.lidHelperReady && !mac.lidWanted))
            }
            if let running {
                Button("Stop \(running.title)", systemImage: "stop.circle", role: .destructive) { app.choose { Task { await app.work.cancel(running.id) } } }
                    .disabled(running.cancelRequested)
            }
        }
    }

    private var viewScreen: some View {
        let reason = app.viewer.unreachable
        return Button { app.watch(.display) } label: { PanelRow(title: "View screen", symbol: "display") }
            .buttonStyle(.plain)
            .disabled(reason != nil)
            .accessibilityHint(reason.map { Text($0) } ?? Text("Shows your Mac's screen"))
    }

    private func approvals(_ latest: ApprovalView, count: Int) -> some View {
        Button { app.present(.approval(latest.id)) } label: {
            PanelRow(title: "Approvals", symbol: "hand.raised", detail: String(localized: "\(count) waiting"), detailTone: .warning)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !latest.requiresHold {
                Button("Allow once", systemImage: "checkmark") { app.choose { Task { await app.work.decide(latest.id, .allowOnce, holdMs: 0) } } }
            }
            Button("Deny", systemImage: "xmark", role: .destructive) { app.choose { Task { await app.work.decide(latest.id, .deny, holdMs: 0) } } }
            Button("Review", systemImage: "doc.text.magnifyingglass") { app.choose { app.present(.approval(latest.id)) } }
        }
    }
}

/// Rick's mark, name and the line under it: what he is doing, or else how the Mac is.
private struct PanelHeader: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let thread = app.thread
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
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .combine)
    }

    private var status: (text: String, tone: RickTone?)? {
        if let status = app.thread.statusLine { return (status, app.thread.statusTone) }
        if app.sync.status == .offline { return (String(localized: "Offline"), nil) }
        guard let mac = app.work.mac else { return (String(localized: "No Mac yet"), nil) }
        return ("\(mac.name): \(mac.look.title)", mac.look.tone)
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
        if let detail { Text(verbatim: detail).font(.rickCaption).foregroundStyle(detailTone?.color ?? Color.rickTextSecondary).lineLimit(1) }
    }
}
