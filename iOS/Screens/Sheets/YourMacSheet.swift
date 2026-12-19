import RCore
import RDesign
import RHome
import RPhone
import RSync
import SwiftUI
import UIKit

/// The Mac behind the header capsule: whether it is reachable, what it is doing now, the two settings that change on the Mac itself, and its MCP servers, skills and apps.
struct YourMacSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    /// What the person just chose, until the Mac reports it back. The Mac applies a change when it next syncs, so its own value lags.
    @State private var stay: Bool?
    @State private var lid: Bool?
    @State private var sending = false
    @State private var failure: String?
    @State private var checking = false
    @State private var check: SyncModel.MacCheck?
    @ScaledMetric(relativeTo: .footnote) private var dot = RickSize.dot

    var body: some View {
        RickSheet("Your Mac") {
            VStack(alignment: .leading, spacing: RickSpacing.lg) {
                statusLine
                syncNote
                if let mac = app.work.mac { known(mac) } else { unknown }
            }
        }
        .onChange(of: app.work.mac?.stayReachable) { stay = nil }
        .onChange(of: app.work.mac?.lidWanted) { lid = nil }
        .liveWhilePresented(app.work.mac != nil, work: app.work)
    }

    // MARK: status

    /// One line on how things stand right now: the phone offline, or the Mac online (and plugged in or not), on battery, in low power mode, asleep or with Rick closed.
    @ViewBuilder
    private var statusLine: some View {
        let offline = app.sync.status == .offline
        let mac = app.work.mac
        let text: String? = if offline {
            String(localized: "Offline")
        } else if let mac {
            switch mac.state {
            case .online: mac.plugged == true ? String(localized: "\(mac.name) online, plugged in") : String(localized: "\(mac.name) online")
            case .onBattery: String(localized: "\(mac.name) on battery")
            case .lowPower: String(localized: "\(mac.name) in low power mode")
            case .asleep: String(localized: "\(mac.name) asleep")
            case .notRunning: String(localized: "Rick is closed on \(mac.name)")
            case .unknown: String(localized: "Status unknown")
            }
        } else {
            nil
        }
        let tone: RickTone? = switch (offline, mac?.state) {
        case (false, .online): .success
        case (false, .asleep): .warning
        default: nil
        }
        if let text {
            HStack(spacing: RickSpacing.xs) {
                if let tone { Circle().fill(tone.color).frame(width: dot, height: dot).accessibilityHidden(true) }
                Text(verbatim: text).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: no Mac

    private var unknown: some View {
        let label: LocalizedStringKey = checking ? "Checking" : check != nil ? "Check again" : "Connect to Mac"
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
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
            case .unanswered: SheetFailure(text: String(localized: "iCloud did not answer. Check your connection and try again.")).transition(.opacity)
            case .usable: diagnosis(account: nil).transition(.opacity)
            case .blocked(let account): diagnosis(account: account).transition(.opacity)
            case nil: EmptyView()
            }
        }
        .rickAnimation(.morph, value: check)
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

    private func diagnosis(account: SyncUnavailable?) -> some View {
        let environment: LocalizedStringKey = switch CloudKitEntitlement.environment {
        case .production?: "iCloud environment: Production"
        case .development?: "iCloud environment: Development"
        case nil: "iCloud environment: unknown"
        }
        var failed: String?
        if case .error(let message)? = app.sync.status { failed = message }
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            if let account { Text(verbatim: account.explanation) } else { Text("iCloud account: signed in") }
            Text(environment)
            SheetFailure(text: failed.map { String(localized: "Last sync error: \($0)") })
            Text(nextStep(account: account)).foregroundStyle(Color.rickTextPrimary)
        }
        .font(.rickFootnote)
        .foregroundStyle(Color.rickTextSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
    }

    /// The one thing to do next, most likely cause first. The Mac's own environment is not visible from here, so a Debug Mac is named as the suspect.
    private func nextStep(account: SyncUnavailable?) -> LocalizedStringKey {
        if account != nil { return "Fix iCloud on this iPhone, then check again." }
        if app.sync.status == .offline { return "You're offline. Reconnect to the internet, then check again." }
        if case .error? = app.sync.status { return "iCloud had a problem. Wait a moment, then check again." }
        return switch CloudKitEntitlement.environment {
        case .development?: "Open Rick on your Mac and turn on Take work from my iPhone. This iPhone uses the Development environment, so your Mac must be a Debug build too."
        default: "Open Rick on your Mac and turn on Take work from my iPhone. If it is on, your Mac may be using a different iCloud environment than this iPhone, such as a Debug build."
        }
    }

    // MARK: the Mac

    @ViewBuilder
    private func known(_ mac: MacPresenceView) -> some View {
        header(mac)
        viewScreen
        if let task = rightNow { rightNowCard(task) }
        settings(mac)
        facts
        Text("Works on power and on battery. On battery it lets go at 30% and when the Mac gets too hot; a closed lid on battery stays awake only for a running task, up to 30 minutes.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        MacConnections()
    }

    private func header(_ mac: MacPresenceView) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text(verbatim: mac.name).font(.rickTitle).foregroundStyle(Color.rickTextPrimary)
            if let model = mac.model { Text(verbatim: model).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            if mac.state.isAway {
                HStack(spacing: RickSpacing.xxs) {
                    Text("Last seen")
                    RelativeTimeText(date: mac.lastSeen)
                }
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
            }
        }
    }

    /// Nothing streams until this is tapped, and the viewer stops when it closes.
    private var viewScreen: some View {
        let reason = app.viewer.unreachable
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Button { app.watch(.display) } label: {
                Label("View screen", systemImage: "display").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(reason != nil)
            if let reason { Text(reason).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
        }
    }

    /// The task the Mac is working on. One still waiting for the Mac to wake is counted under "Waiting for this Mac" instead.
    private var rightNow: MacTaskView? {
        app.work.snapshot.tasks.lazy.filter { !$0.state.isTerminal && $0.state != .requested }.max { $0.updatedAt < $1.updatedAt }
    }

    private func rightNowCard(_ task: MacTaskView) -> some View {
        let stopLabel: LocalizedStringKey = task.cancelRequested ? "Stopping" : "Stop"
        return VStack(alignment: .leading, spacing: RickSpacing.md) {
            Text("Right now").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary)
            Button { app.sheet = .macWork(task.id) } label: {
                HStack(spacing: RickSpacing.sm) {
                    VStack(alignment: .leading, spacing: RickSpacing.hair) {
                        Text(verbatim: task.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                        if !task.progress.isEmpty { Text(verbatim: task.progress).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: RickSpacing.sm)
                    Image(systemName: "chevron.forward").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).flipsForRightToLeftLayoutDirection(true)
                }
                .frame(minHeight: RickSize.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens the task"))
            Button(role: .destructive) { stop(task.id) } label: {
                Text(stopLabel).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(task.cancelRequested || sending)
        }
        .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
    }

    private func stop(_ id: TaskID) {
        guard !sending else { return }
        sending = true
        Task {
            await app.work.cancel(id)
            failure = app.work.failure
            sending = false
        }
    }

    // MARK: settings on the Mac

    private func settings(_ mac: MacPresenceView) -> some View {
        let reachable = !app.sync.isUnavailable
        let lidOn = lid ?? mac.lidWanted
        return VStack(alignment: .leading, spacing: RickSpacing.md) {
            Toggle("Stay reachable on power and battery", isOn: Binding { stay ?? mac.stayReachable } set: { change(stay: $0) })
            Toggle("Keep awake with the lid closed", isOn: Binding { lidOn } set: { change(lid: $0) })
                .disabled(!mac.lidHelperReady && !lidOn)
            if !mac.lidHelperReady, !lidOn { Text("Needs a one-time setup on your Mac.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            if let reason = mac.holdReason, let until = mac.holdUntil, until > .now, !mac.state.isAway {
                Text("Awake for \(reason) until \(until.formatted(date: .omitted, time: .shortened))").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            if let note = holdNote(mac) { Text(note).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            Button { save(stayReachable: nil, lidAwake: nil, awakeUntil: .now.addingTimeInterval(3_600)) } label: {
                Text("Keep Mac awake for 1 hour").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            if let note = applyNote(mac) { Text(note).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            SheetFailure(text: failure)
        }
        .font(.rickRow)
        .tint(Color.rickAccent)
        .disabled(!reachable)
        .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
    }

    private func change(stay on: Bool) {
        stay = on
        save(stayReachable: on, lidAwake: nil)
    }

    private func change(lid on: Bool) {
        lid = on
        save(stayReachable: nil, lidAwake: on)
    }

    private func save(stayReachable: Bool?, lidAwake: Bool?, awakeUntil: Date? = nil) {
        Task {
            await app.work.setPreference(stayReachable: stayReachable, lidAwake: lidAwake, awakeUntil: awakeUntil)
            failure = app.work.failure
            if failure != nil {
                if stayReachable != nil { stay = nil }
                if lidAwake != nil { lid = nil }
            }
        }
    }

    private func applyNote(_ mac: MacPresenceView) -> LocalizedStringKey? {
        if case .offline = app.sync.status { return "You're offline. The change reaches your Mac when you're back online." }
        return mac.state.isAway ? "The change syncs through iCloud the next time your Mac is awake." : nil
    }

    private func holdNote(_ mac: MacPresenceView) -> LocalizedStringKey? {
        guard !mac.state.isAway else { return nil }
        return switch mac.holdRelease {
        case .batteryLow: "Paused: the battery is at 30% or lower."
        case .thermal: "Closed lid paused: your Mac is too hot."
        case .critical: "Paused: your Mac is far too hot."
        case .lidOnBattery: "Closed lid paused after 30 minutes on battery."
        case .conflict: "Closed lid paused: another app turned sleep back on."
        case .timeCap: "Paused after one day awake."
        case .helperUnavailable: mac.lidHelperReady ? "The closed-lid hold is not responding on your Mac." : nil
        case nil: nil
        }
    }

    // MARK: facts

    private var facts: some View {
        let waiting = app.work.snapshot.tasks.count { $0.state == .requested }
        return VStack(alignment: .leading, spacing: RickSpacing.md) {
            LabeledContent("Connection") {
                Text(connection).contentTransition(.opacity).rickAnimation(.value, value: app.sync.linkState)
            }
            LabeledContent("Last synced") {
                if let date = app.sync.lastSynced { RelativeTimeText(date: date) } else { Text("Not yet") }
            }
            LabeledContent("Waiting for this Mac") {
                if waiting == 0 { Text("Nothing") } else { Text("\(waiting) tasks") }
            }
        }
        .font(.rickRow)
        .foregroundStyle(Color.rickTextPrimary)
        .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
    }

    private var connection: LocalizedStringKey {
        switch app.sync.linkState {
        case .nearby: "Direct on this network"
        case .direct: "Direct over the internet"
        case .tailnet: "Direct through Tailscale"
        case .offline: "iCloud"
        }
    }

    // MARK: iCloud

    @ViewBuilder
    private var syncNote: some View {
        switch app.sync.status {
        case .unavailable(let reason):
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                Label("iCloud isn't available", systemImage: RickTone.warning.symbol).font(.rickRowEmphasis).foregroundStyle(Color.rickWarning)
                Text(reason.explanation).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                if reason == .noAccount, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button { openURL(url) } label: { Text("Open Settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                        .buttonStyle(.rick(.secondary))
                }
            }
            .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
        case .offline:
            Label("You're offline. Rick reaches your Mac again when you're back online.", systemImage: "wifi.slash")
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
        case nil, .idle, .syncing, .error:
            EmptyView()
        }
        if app.sync.localNetworkDenied {
            Label("Allow Local Network for Rick in Settings to reach your Mac directly on this network.", systemImage: "network.slash")
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
        }
    }
}

extension MacPresenceView.State {
    var isAway: Bool {
        switch self {
        case .asleep, .notRunning, .unknown: true
        case .online, .onBattery, .lowPower: false
        }
    }
}
