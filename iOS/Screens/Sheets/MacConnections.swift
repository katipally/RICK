import RDesign
import RPhone
import SwiftUI

/// The Mac's MCP servers, skills and app settings inside "Your Mac". Servers and skills switch on and off here and the Mac applies the change; adding or removing them, app control and Safari stay on the Mac.
/// It shows the Mac's last shared snapshot at any time, and locks the switches while the Mac or iCloud cannot take a change.
struct MacConnections: View {
    @Environment(AppModel.self) private var app

    private static let skillPreview = 8

    var body: some View {
        if let mac = app.work.mac, let snapshot = app.work.connections[mac.id] {
            let reason = ConnectionsLock.reason(app)
            VStack(alignment: .leading, spacing: RickSpacing.lg) {
                if let reason {
                    VStack(alignment: .leading, spacing: RickSpacing.hair) {
                        Text(reason)
                        HStack(spacing: RickSpacing.xxs) {
                            Text("As of")
                            RelativeTimeText(date: snapshot.updatedAt)
                        }
                    }
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
                }
                section("MCP servers") {
                    if snapshot.servers.isEmpty { empty("No MCP servers on your Mac") }
                    ForEach(snapshot.servers) { server in
                        ConnectionRow(kind: .mcp, id: server.name, enabled: server.enabled, locked: reason != nil) { ServerDetail(server: server) }
                    }
                }
                section("Skills") {
                    if snapshot.skills.isEmpty { empty("No skills on your Mac") }
                    ForEach(snapshot.skills.prefix(Self.skillPreview)) { skill in
                        ConnectionRow(kind: .skill, id: skill.name, enabled: skill.enabled, locked: reason != nil) { SkillDetail(skill: skill) }
                    }
                    if snapshot.skills.count > Self.skillPreview {
                        NavigationLink { MacSkillsScreen() } label: {
                            HStack {
                                Text("Show all \(snapshot.skills.count) skills")
                                Spacer(minLength: RickSpacing.sm)
                                Image(systemName: "chevron.forward").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).flipsForRightToLeftLayoutDirection(true)
                            }
                            .font(.rickRow)
                            .foregroundStyle(Color.rickTextPrimary)
                            .frame(minHeight: RickSize.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                section("Apps") {
                    LabeledContent("Rick controls apps") { Text(snapshot.appControl ? LocalizedStringKey("On") : "Off") }
                    LabeledContent("Use my Safari") { Text(snapshot.safari ? LocalizedStringKey("On") : "Off") }
                    Text("Change on your Mac").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
                Text("Changes apply on your Mac.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
        } else if app.work.mac != nil {
            Text("Your Mac has not shared its connections yet. Open Rick on your Mac.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: title)
            VStack(alignment: .leading, spacing: RickSpacing.md) { content() }
                .font(.rickRow)
                .foregroundStyle(Color.rickTextPrimary)
                .tint(Color.rickAccent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
        }
    }

    private func empty(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
    }
}

/// Every skill the Mac shared, for when the sheet shows only the first few. It reads the snapshot itself, so it stays current while open.
private struct MacSkillsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let skills = app.work.mac.flatMap { app.work.connections[$0.id] }?.skills ?? []
        let locked = ConnectionsLock.reason(app) != nil
        List {
            ForEach(skills) { skill in
                ConnectionRow(kind: .skill, id: skill.name, enabled: skill.enabled, locked: locked) { SkillDetail(skill: skill) }
                    .listRowBackground(Color.rickSurface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .background(Color.rickSolid)
        .navigationTitle("Skills")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Why the switches are locked, or nil when the Mac can take a change: iCloud is refused, the phone is offline, or the Mac is asleep or has Rick closed. Changes reach a Mac only while it is awake.
private enum ConnectionsLock {
    @MainActor static func reason(_ app: AppModel) -> LocalizedStringKey? {
        if app.sync.isUnavailable { return "iCloud isn't available, so changes cannot reach your Mac." }
        if app.sync.status == .offline { return "You're offline, so changes cannot reach your Mac." }
        guard let mac = app.work.mac, !mac.state.isAway else { return "Your Mac is asleep or Rick is closed on it." }
        return nil
    }
}

/// One switch. Turning something on asks first, since it lets Rick use more on the Mac; turning it off does not. The choice shows at once and clears when the Mac reports the new state.
private struct ConnectionRow<Detail: View>: View {
    @Environment(AppModel.self) private var app
    let kind: ConnectionKind
    let id: String
    let enabled: Bool
    let locked: Bool
    let detail: Detail
    @State private var chosen: Bool?
    @State private var confirming = false
    @State private var failure: String?

    init(kind: ConnectionKind, id: String, enabled: Bool, locked: Bool, @ViewBuilder detail: () -> Detail) {
        self.kind = kind; self.id = id; self.enabled = enabled; self.locked = locked; self.detail = detail()
    }

    var body: some View {
        let shown = locked ? enabled : chosen ?? enabled
        Toggle(isOn: Binding { shown } set: { on in if on { confirming = true } else { send(false) } }) {
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(verbatim: id).font(.rickRow).foregroundStyle(Color.rickTextPrimary)
                detail.font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                if !locked, let chosen, chosen != enabled { Text("Waiting for your Mac").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                SheetFailure(text: failure)
            }
        }
        .disabled(locked)
        .onChange(of: enabled) { chosen = nil }
        .task(id: chosen) {
            guard chosen != nil else { return }
            try? await Task.sleep(for: .seconds(WorkLimits.connectionRequestWindow))
            chosen = nil
        }
        .confirmationDialog("Turn this on?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Turn on") { send(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if kind == .mcp { Text("Your Mac will start connecting to \(id), and Rick can use its tools there.") } else { Text("Rick will be able to use the \(id) skill on your Mac.") }
        }
    }

    private func send(_ on: Bool) {
        chosen = on
        failure = nil
        Task {
            await app.work.setConnection(kind, id: id, enabled: on)
            failure = app.work.failure
            if failure != nil { chosen = nil }
        }
    }
}

private struct ServerDetail: View {
    let server: ConnectionsSnapshot.Server

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            Text(verbatim: [server.account, server.host, server.transport == "http" ? "HTTP" : "stdio"].compactMap { $0 }.joined(separator: " · "))
            if server.enabled { status }
        }
    }

    private var status: some View {
        let (text, tone): (LocalizedStringKey, RickTone) = switch server.status {
        case .ok: ("Connected", .success)
        case .connecting: ("Connecting", .neutral)
        case .failed: ("Failed", .error)
        case .needsSignIn: ("Needs sign-in on your Mac", .warning)
        case .untested: ("Not tested yet", .neutral)
        }
        return Label { Text(text) } icon: { Image(systemName: tone.symbol) }.foregroundStyle(tone.color)
    }
}

private struct SkillDetail: View {
    let skill: ConnectionsSnapshot.Skill

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            if !skill.summary.isEmpty { Text(verbatim: skill.summary) }
            ForEach(skill.needs, id: \.server) { need in
                let (state, tone): (String, RickTone) = switch need.state {
                case .connected: (String(localized: "connected"), .success)
                case .configured: (String(localized: "configured"), .neutral)
                case .missing: (String(localized: "missing on your Mac"), .error)
                case .disabled: (String(localized: "turned off"), .warning)
                case .failed: (String(localized: "failed"), .error)
                }
                Label { Text("MCP \(need.server): \(state)") } icon: { Image(systemName: tone.symbol) }.foregroundStyle(tone.color)
            }
        }
    }
}
