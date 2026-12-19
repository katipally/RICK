import AppKit
import RApps
import RTools
import SwiftUI

/// The one switch for Rick using your apps, then every app on this Mac: those with a CLI Rick made, and those Rick could make one for.
struct AppsPane: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var query = ""

    var body: some View {
        let connector = core.appConnector, control = core.settingsFile.value.appControl
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            SettingsSection {
                SettingsToggle("Let Rick control apps",
                               footnote: "Rick can use your apps for you. Turn this off and Rick will not operate any app. Unless you let Rick act freely until you quit, it asks before it deletes or sends something.",
                               isOn: Binding(get: { control }, set: { value in report.attempt { try core.setAppControl(value) } }))
            }
            SettingsSection { SafariRow(core: core) }
            HStack(spacing: RickSpacing.sm) {
                ListSearchField(title: "Search apps", prompt: "Search apps", text: $query).onExitCommand { query = "" }
                Button { Task { await connector.refreshInstalled(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.rick(.ghost, size: .bare)).disabled(connector.scanning).help("Look for apps again").accessibilityLabel("Look for apps again")
            }
            list(connector: connector, control: control)
        }
        .taskAfterSwap(id: true, waits: connector.installed != nil) { await connector.reload(); await connector.refreshInstalled() }
    }

    @ViewBuilder private func list(connector: AppConnector, control: Bool) -> some View {
        if let apps = connector.installed {
            let listing = AppsListing(apps: apps, maps: connector.maps, channels: connector.channels, query: query)
            let paths = Dictionary(apps.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
            if listing.connected.isEmpty && listing.available.isEmpty {
                RickEmptyState(symbol: "app.dashed", title: apps.isEmpty ? "No apps found" : "No matching apps", message: apps.isEmpty ? nil : "Try another search.")
                    .frame(maxWidth: .infinity, minHeight: RickSize.emptyPane)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.xs) {
                        if !listing.connected.isEmpty {
                            RickSectionHeader(title: "Connected")
                            ForEach(listing.connected, id: \.bundleID) { map in
                                ConnectedAppRow(map: map, phase: connector.phases[map.bundleID], path: paths[map.bundleID], core: core).opacity(control ? 1 : RickOpacity.disabled)
                                    .id("connected." + map.bundleID)
                            }
                        }
                        if !listing.available.isEmpty {
                            RickSectionHeader(title: "On this Mac").padding(.top, listing.connected.isEmpty ? 0 : RickSpacing.sm)
                            ForEach(listing.available) { app in
                                AvailableAppRow(app: app, channels: connector.channels[app.id], phase: connector.phases[app.id], core: core)
                            }
                        }
                    }
                    .padding(.vertical, RickSpacing.xs)
                }
                .scrollBounceBehavior(.basedOnSize)
                .rickScrollEdges()
            }
        } else {
            RickLoading(slow: String(localized: "Finding your apps is taking a while.")) { Task { await connector.refreshInstalled(force: true) } }
        }
    }
}

/// "Use my Safari": the switch, then what macOS and Safari must allow for it, each with its state and the way to turn it on.
private struct SafariRow: View {
    let core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var granted = false
    /// What Safari last said about the setting; nil until Rick has run a script there.
    @State private var javaScript: Bool?

    var body: some View {
        let on = core.settingsFile.value.safariConnector
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            SettingsToggle("Use my Safari",
                           footnote: "Rick can use your own Safari, where you are signed in, in tabs it opens itself. It asks before it opens a page there, never types passwords, codes or card numbers, and leaves your other tabs alone.",
                           isOn: Binding(get: { on }, set: { value in report.attempt { try core.settingsFile.update { $0.safariConnector = value } } }))
            if on {
                SettingsRow("Automation for Safari", footnote: "macOS asks once whether Rick may control Safari.") {
                    if granted {
                        StatusLabel(text: "Allowed", tone: .success)
                    } else {
                        Button("Allow") {
                            Task {
                                granted = await AutomationConsent.grant(SafariConnector.bundleID)
                                if !granted { NSWorkspace.shared.open(AutomationConsent.settingsURL) }
                            }
                        }
                        .buttonStyle(.rick(.secondary, size: .compact)).accessibilityLabel("Let Rick control Safari")
                    }
                }
                SettingsRow("Allow JavaScript from Apple Events",
                            footnote: "In Safari, open Settings > Advanced and turn on Show features for web developers, then turn on Settings > Developer > Allow JavaScript from Apple Events.") {
                    switch javaScript {
                    case true?: StatusLabel(text: "On", tone: .success)
                    case false?: StatusLabel(text: "Off", tone: .warning)
                    case nil: Text("Checked on first use").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
                    }
                }
            }
        }
        .task(id: on) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: SafariConnector.javaScriptNeeded)) { _ in refresh() }
    }

    private func refresh() {
        granted = AutomationConsent.isGranted(SafariConnector.bundleID)
        javaScript = core.toolSystem.safari?.javaScriptAllowed
    }
}

private struct AppIcon: View {
    let path: String?
    let bundleID: String
    @ScaledMetric(relativeTo: .body) private var side = RickSize.fieldMark
    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable().scaledToFit() } else { Color.clear }
        }
        .frame(width: side, height: side).accessibilityHidden(true)
        .task(id: path) {
            guard let found = path ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path else { return }
            icon = NSWorkspace.shared.icon(forFile: found)
        }
    }
}

/// Progress, or the problem that stopped a build, under an app's row. Notes on a build that worked fold open.
private struct BuildStatus: View {
    let name: String
    let phase: AppConnectPhase
    let cancel: () -> Void
    @State private var open = false

    var body: some View {
        switch phase {
        case .probing, .designing, .checking:
            HStack(spacing: RickSpacing.sm) {
                ProgressView().controlSize(.small)
                Text(label).settingsFootnote(.rickTextSecondary).frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel", action: cancel).buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Cancel making the CLI for \(name)")
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Making the CLI for \(name): \(label)")
        case .failed(let problem):
            StatusLabel(text: "\(problem)", tone: .error)
        case .done(_, let issues) where !issues.isEmpty:
            Button { open.toggle() } label: {
                HStack(spacing: RickSpacing.xs) {
                    Text("\(issues.count) notes from the check").font(.rickCaption)
                    RickChevron(open: open)
                }
                .foregroundStyle(Color.rickTextSecondary).rickHitTarget()
            }
            .buttonStyle(.plain).accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
            if open { ForEach(issues, id: \.self) { Text($0).settingsFootnote().textSelection(.enabled) } }
        case .done: EmptyView()
        }
    }

    private var label: LocalizedStringResource {
        switch phase {
        case .probing: "Looking at the app…"
        case .designing: "Designing commands…"
        default: "Checking commands…"
        }
    }
}

private struct AvailableAppRow: View {
    let app: MacApp
    /// Nil while the app has not been looked at yet.
    let channels: AppChannels?
    let phase: AppConnectPhase?
    let core: RickCore

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(spacing: RickSpacing.sm) {
                AppIcon(path: app.path, bundleID: app.id)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(app.name).font(.rickBody).lineLimit(2).help(app.id)
                    if let channels {
                        Text(channels.canGenerate ? channels.caption : String(localized: "No scripting, URL scheme or command-line tool found.", comment: "Why Rick cannot make a CLI for an app"))
                            .settingsFootnote()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            if let phase { BuildStatus(name: app.name, phase: phase) { core.appConnector.cancel(bundleID: app.id) } }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    @ViewBuilder private var trailing: some View {
        if phase?.isRunning == true {
            EmptyView()
        } else if let channels {
            if channels.canGenerate {
                Button(isFailed ? LocalizedStringKey("Try again") : "Create CLI") { Task { _ = try? await core.connectApp(at: URL(fileURLWithPath: app.path)) } }
                    .buttonStyle(.rick(.secondary, size: .compact)).accessibilityLabel(isFailed ? "Try again to create a CLI for \(app.name)" : "Create a CLI for \(app.name)")
            } else {
                Text("No control channel").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            }
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("Looking at \(app.name)")
        }
    }

    private var isFailed: Bool {
        if case .failed = phase { true } else { false }
    }
}

private struct ConnectedAppRow: View {
    let map: AppMap
    let phase: AppConnectPhase?
    /// Where the app is installed, or nil when it is gone, which leaves Regenerate off.
    let path: String?
    let core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var open = false
    /// What this version changed against the one before it, shown under View changes; nil there means no earlier version is kept.
    @State private var changes: AppMapDiff?
    @State private var showsChanges = false
    @State private var granted = true

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(spacing: RickSpacing.sm) {
                Button { open.toggle() } label: {
                    HStack(spacing: RickSpacing.sm) {
                        AppIcon(path: path, bundleID: map.bundleID)
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                            Text(map.appName).font(.rickBody).lineLimit(2)
                            Text(map.summary).settingsFootnote().lineLimit(open ? nil : 2)
                            Text("\(map.commands.count) commands").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        RickChevron(open: open)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("\(map.appName), \(map.commands.count) commands").accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
                actions
            }
            if let phase { BuildStatus(name: map.appName, phase: phase) { core.appConnector.cancel(bundleID: map.bundleID) } }
            if open { details; commands }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .rickAnimation(.reveal, value: open)
        .task(id: open) { if open { granted = AutomationConsent.isGranted(map.bundleID) } }
        .onChange(of: map.version) { showsChanges = false }
    }

    private var versionLine: String {
        let made = map.generatedAt.formatted(date: .abbreviated, time: .omitted)
        return map.appVersion.isEmpty ? String(localized: "CLI version \(map.version), made \(made)")
            : String(localized: "CLI version \(map.version), made \(made) for app version \(map.appVersion)", comment: "Under a connected app: which version of its CLI this is, when Rick made it, and for which version of the app")
    }

    /// Scripts need macOS Automation for the app; URL schemes and command-line tools do not.
    private var needsGrant: Bool { !granted && map.commands.contains { $0.backend.route == .appleScript } }

    private var details: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text(versionLine).settingsFootnote()
            if needsGrant { StatusLabel(text: "macOS Automation permission is missing, so Rick drives \(map.appName) by hand.", tone: .warning) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { buttons }
                VStack(alignment: .leading, spacing: RickSpacing.xs) { buttons }
            }
            .buttonStyle(.rick(.ghost, size: .compact))
            if showsChanges { changeList }
        }
        .padding(.top, RickSpacing.xs)
    }

    @ViewBuilder private var buttons: some View {
        Button("Regenerate") { if let path { Task { _ = try? await core.connectApp(at: URL(fileURLWithPath: path)) } } }
            .disabled(path == nil || phase?.isRunning == true).accessibilityLabel("Regenerate the CLI for \(map.appName)")
        Button(showsChanges ? "Hide changes" : "View changes") {
            if showsChanges { showsChanges = false } else { Task { changes = await core.appConnector.changes(bundleID: map.bundleID); showsChanges = true } }
        }
        if needsGrant {
            Button("Grant") {
                Task {
                    granted = await AutomationConsent.grant(map.bundleID)
                    if !granted { NSWorkspace.shared.open(AutomationConsent.settingsURL) }
                }
            }
            .accessibilityLabel("Let Rick control \(map.appName)")
        }
    }

    @ViewBuilder private var changeList: some View {
        if let changes, !changes.isEmpty {
            changeRow("Added", changes.added)
            changeRow("Changed", changes.changed)
            changeRow("Removed", changes.removed)
        } else {
            Text(changes == nil ? "No earlier version" : "No changes from the version before").settingsFootnote()
        }
    }

    @ViewBuilder private func changeRow(_ title: LocalizedStringResource, _ names: [String]) -> some View {
        if !names.isEmpty { Text("\(String(localized: title)): \(names.joined(separator: ", "))").settingsFootnote().textSelection(.enabled) }
    }

    private var actions: some View {
        Menu {
            Button("Remove", role: .destructive) { report.perform { try await core.disconnectApp(bundleID: map.bundleID) } }
        } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.rick(.ghost, size: .bare)).fixedSize().accessibilityLabel("Actions for \(map.appName)")
    }

    private var commands: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            ForEach(map.groups, id: \.name) { group in
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Text(group.name).font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader)
                    ForEach(group.commands, id: \.name) { command in
                        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                                HStack(spacing: RickSpacing.xs) {
                                    Text(command.name).font(.rickCaption.monospaced())
                                    RiskBadge(risk: command.risk)
                                }
                                if !command.summary.isEmpty { Text(command.summary).settingsFootnote() }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle("", isOn: Binding(get: { command.enabled }, set: { on in report.perform { try await core.setAppCommandEnabled(command.name, enabled: on, bundleID: map.bundleID) } }))
                                .labelsHidden().accessibilityLabel("\(command.name) in \(map.appName)").toggleStyle(RickToggleStyle(showsLabel: false))
                        }
                    }
                }
            }
        }
        .padding(.top, RickSpacing.xs)
    }
}

private struct RiskBadge: View {
    let risk: AppRisk

    private var title: String {
        switch risk {
        case .read: String(localized: "Read", comment: "Command risk badge")
        case .write: String(localized: "Changes", comment: "Command risk badge")
        case .destructive: String(localized: "Destructive", comment: "Command risk badge")
        }
    }

    private var tone: Color {
        switch risk {
        case .read: .rickTextSecondary
        case .write: .rickWarning
        case .destructive: .rickError
        }
    }

    var body: some View {
        Text(title).font(.rickFootnote).foregroundStyle(tone).lineLimit(1)
            .padding(.horizontal, RickSpacing.xs).padding(.vertical, RickSpacing.xxs)
            .background(Capsule().strokeBorder(tone.opacity(0.5), lineWidth: RickSize.hairline))
            .accessibilityLabel("Risk: \(title)")
    }
}
