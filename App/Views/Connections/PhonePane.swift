import REngine
import RHome
import RSync
import SwiftUI

/// Connections > iPhone: what your iPhone may do with this Mac, what reaches it, when you count as away, and how the Mac stays reachable.
struct PhonePane: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var phones: [PhoneService.Phone] = []
    @State private var confirmingErase = false
    @State private var confirmingReset = false
    @State private var lid = LidHelperControl()
    @State private var reconnecting = false
    @State private var check: PhoneService.Check?
    @State private var unanswered = false

    var body: some View {
        if let phone = core.phone {
            let enabled = core.settingsFile.value.phoneEnabled
            SettingsPage {
                SettingsSection("iPhone") { header(phone, enabled: enabled) }
                SettingsSection("What my iPhone can do") { abilities(enabled: enabled) }
                if enabled {
                    SettingsSection("What goes to my iPhone") { deliveries }
                    SettingsSection("When I am away") { away }
                }
                // Tasks, scheduled work and a keep awake hold the Mac with the link off too, so their switches and the hold stay in view.
                SettingsSection("Stay reachable") { reachable(phone) }
                if enabled { SettingsDisclosure("Advanced") { advanced(phone) } }
                SettingsDisclosure("How it works") { guide }
            }
            .task(id: phone.link) { phones = enabled ? await phone.phones() : [] }
            .onAppear { lid.refresh() }
            .heldConfirmationDialog("Reset the link to your iPhones?", isPresented: $confirmingReset) {
                Button("Reset", role: .destructive) { report.perform { try await phone.resetLink() } }
            } message: { Text("They disconnect and trust this Mac again once iCloud Keychain has synced.") }
            .heldConfirmationDialog("Delete Rick's data from iCloud?", isPresented: $confirmingErase) {
                Button("Delete", role: .destructive) { report.perform { try await phone.eraseFromICloud() } }
            } message: { Text("This Mac keeps its own copy, and syncing starts again while the link is on.") }
        }
    }

    /// One owner rule, saved as it changes.
    private func rule<Value>(_ key: WritableKeyPath<PhoneSettings, Value>) -> Binding<Value> {
        Binding(get: { core.settingsFile.value.phone[keyPath: key] }, set: { value in report.attempt { try core.settingsFile.update { $0.phone[keyPath: key] = value } } })
    }

    // MARK: status

    @ViewBuilder private func header(_ phone: PhoneService, enabled: Bool) -> some View {
        SettingsRow("Reconnect iPhone", footnote: "Sends this Mac's status to iCloud now and checks whether your iPhone has shown up.") {
            HStack(spacing: RickSpacing.xs) {
                if reconnecting { ProgressView().controlSize(.small) }
                Button("Reconnect") { reconnect(phone, enabled: enabled) }.disabled(reconnecting)
            }
        }
        if enabled {
            if let newest = phones.first {
                Text("\(newest.name), seen \(newest.seen.formatted(.relative(presentation: .named)))").font(.rickBody).lineLimit(2).truncationMode(.middle)
            } else {
                Text("No iPhone has connected yet. Open Rick on your iPhone and sign in with this iCloud account.").settingsFootnote()
            }
            status(phone)
            if let tailnet = phone.tailnet { StatusLabel(text: "Tailscale: reachable at \(tailnet)", tone: .success) }
            if !phone.linkSharesTrust { StatusLabel(text: "iPhone can't reach this Mac: iCloud Keychain sharing unavailable in this build", tone: .warning) }
        }
        if unanswered { StatusLabel(text: "iCloud did not answer. Check your connection and try again.", tone: .warning) }
    }

    private func reconnect(_ phone: PhoneService, enabled: Bool) {
        guard !reconnecting else { return }
        reconnecting = true
        report.perform {
            defer { reconnecting = false }
            if !enabled { try core.settingsFile.update { $0.phoneEnabled = true } }
            let found = await withTimeout(.seconds(25)) { await phone.reconnect() }
            unanswered = found == nil
            check = found
            phones = await phone.phones()
        }
    }

    @ViewBuilder private func status(_ phone: PhoneService) -> some View {
        switch phone.link {
        case .idle(let last?): StatusLabel(text: "Synced \(last.formatted(.relative(presentation: .named)))", tone: .success)
        case .idle(nil): StatusLabel(text: "Ready", tone: .success)
        case .syncing: StatusLabel(text: "Syncing", tone: .neutral)
        case .offline: StatusLabel(text: "Offline, retrying", tone: .warning)
        case .error(let message): StatusLabel(text: "\(message)", tone: .error)
        case .unavailable(.noAccount): StatusLabel(text: "Sign in to iCloud in System Settings to link your iPhone.", tone: .warning)
        case .unavailable(.restricted): StatusLabel(text: "iCloud is restricted on this Mac, so the iPhone link is not active.", tone: .warning)
        case .unavailable(.couldNotDetermine), .unavailable(.temporarilyUnavailable): StatusLabel(text: "iCloud is not answering. Rick keeps trying.", tone: .warning)
        case .unavailable(.disabled), nil: StatusLabel(text: "Connecting", tone: .neutral)
        }
    }

    // MARK: rules

    @ViewBuilder private func abilities(enabled: Bool) -> some View {
        SettingsToggle("Take work", footnote: "Your iPhone can ask this Mac to do things. Both devices need the same iCloud account.",
                       isOn: Binding(get: { enabled }, set: { on in report.attempt { try core.settingsFile.update { $0.phoneEnabled = on } } }))
        Group {
            SettingsToggle("Watch the screen", footnote: "Your iPhone can show what this Mac is doing.", isOn: rule(\.canView))
            SettingsToggle("Take control", footnote: "Your iPhone can click and type on this Mac. Anyone at the Mac can take it back.", isOn: rule(\.canControl))
            SettingsToggle("Approve actions", footnote: "Your iPhone can allow an action once. This Mac can still answer first.", isOn: rule(\.canApprove))
        }.disabled(!enabled)
    }

    @ViewBuilder private var deliveries: some View {
        let suggestions = core.settingsFile.value.phone.sendSuggestions
        SettingsToggle("Questions", footnote: "When a task needs an answer.", isOn: rule(\.sendQuestions))
        SettingsToggle("Approvals", footnote: "When an action waits for your yes.", isOn: rule(\.sendApprovals))
        SettingsToggle("Suggestions", isOn: rule(\.sendSuggestions))
        if suggestions {
            SettingsRow("Up to") {
                RickStepper(label: "Suggestions a day", value: rule(\.suggestionsPerDay), range: PhoneSettings.suggestionsPerDayRange, format: { String(localized: "\($0) a day") })
            }
        }
        SettingsToggle("Finished-task summaries", footnote: "Replies this Mac finishes in a chat your iPhone shares.", isOn: rule(\.sendSummaries))
    }

    @ViewBuilder private var away: some View {
        SettingsToggle("When the screen is locked", isOn: rule(\.awayWhenLocked))
        SettingsRow("When idle", footnote: "With Rick's notch closed. 0 turns this off.") {
            RickStepper(label: "Idle minutes", value: rule(\.awayIdleMinutes), range: PhoneSettings.awayIdleMinutesRange, step: 5,
                        format: { $0 == 0 ? String(localized: "Off") : String(localized: "\($0) min") })
        }
        Text("While you are at the Mac, everything stays on the Mac.").settingsFootnote()
    }

    // MARK: stay reachable

    @ViewBuilder private func reachable(_ phone: PhoneService) -> some View {
        let settings = core.settingsFile.value, hub = phone.hub
        SettingsToggle("Always on", footnote: "Keeps this Mac awake, lid closed included, and brings Rick back if it quits, so routines, goals and iPhone tasks keep running. Turn it off to quit Rick for good. On battery it lets go at 30%, and a closed lid sleeps.",
                       isOn: Binding(get: { settings.alwaysOn }, set: { on in report.attempt { try core.settingsFile.update { $0.alwaysOn = on } } }))
        SettingsToggle("Keep this Mac awake for my iPhone", footnote: "For 10 minutes after your iPhone asks for something. Running tasks and scheduled work keep it awake too. On battery it lets go at 30%, and when the Mac gets too hot.",
                       isOn: Binding(get: { settings.stayReachable }, set: { on in report.perform { await phone.applyMacPreference(stayReachable: on, lidAwake: nil, awakeUntil: nil) } }))
        SettingsToggle("Keep awake with the lid closed", footnote: "On battery only a running task keeps a closed lid awake, for up to 30 minutes.",
                       isOn: Binding(get: { settings.lidAwake }, set: { on in report.perform { await phone.applyMacPreference(stayReachable: nil, lidAwake: on, awakeUntil: nil) } })).disabled(lid.state != .ready)
        LidHelperRow(lid: lid, keeperNeedsApproval: KeeperControl.needsApproval, remove: { report.perform { await lid.uninstall() } })
        let wanted = KeeperControl.wanted(settings, manual: hub.manualUntil), needsHelper = settings.alwaysOn && lid.state != .ready
        if let note = settings.alwaysOn ? alwaysOnNote(hub.status, wanted: wanted) : holdNote(hub.status, wanted: wanted) {
            StatusLabel(text: "\(note)", tone: hub.status?.holdRelease == nil && !needsHelper ? .neutral : .warning)
        }
        SettingsRow(hub.manualUntil == nil ? "Keep awake for 1 hour" : "Kept awake until \((hub.manualUntil ?? .now).formatted(date: .omitted, time: .shortened))") {
            if hub.manualUntil == nil {
                Button("Keep awake") { hub.keepAwake(until: .now.addingTimeInterval(3_600)) }
            } else {
                Button("Stop") { hub.keepAwake(until: nil) }
            }
        }
    }

    /// Always on in one line: what it is doing, or what it needs.
    private func alwaysOnNote(_ status: KeeperStatus?, wanted: Bool) -> String? {
        switch status?.holdRelease {
        case .batteryLow?: return String(localized: "Paused: on battery at 30% or lower")
        case .lidOnBattery?: return String(localized: "Paused: lid closed on battery. Plug in to keep going.")
        default: break
        }
        switch lid.state {
        case .ready: break
        case .needsApproval: return String(localized: "Needs lid helper approval below. Until then a closed lid sleeps.")
        case .notInstalled: return String(localized: "Install the lid helper below. Until then a closed lid sleeps.")
        case .missing: return String(localized: "This build has no admin helper. Until you install a full build of Rick, a closed lid sleeps.")
        case .failed: return String(localized: "The lid helper failed. Try again below. Until then a closed lid sleeps.")
        }
        guard let status else { return holdNote(nil, wanted: wanted) }
        if status.isHolding, status.holdRelease == nil {
            return switch (status.lidAwake, status.onBattery) {
            case (true, true): String(localized: "Holding awake: lid closed, on battery")
            case (true, false): String(localized: "Holding awake: lid closed, on power")
            case (false, true): String(localized: "Holding awake: on battery")
            case (false, false): String(localized: "Holding awake: on power")
            }
        }
        return holdNote(status, wanted: wanted)
    }

    /// What the Mac is held awake for now, or why it is not.
    private func holdNote(_ status: KeeperStatus?, wanted: Bool) -> String? {
        guard let status else { return wanted || KeeperControl.isRegistered ? String(localized: "Rick Keeper is not running.") : nil }
        if let reason = status.reason, reason.kind != .alwaysOn, status.isHolding {
            return String(localized: "Awake for \(reason.label) until \(reason.until.formatted(date: .omitted, time: .shortened))")
        }
        return switch status.holdRelease {
        case .batteryLow?: String(localized: "Let go: the battery is at 30% or lower.")
        case .thermal?: String(localized: "Closed lid let go: the Mac is too hot.")
        case .critical?: String(localized: "Let go: the Mac is far too hot.")
        case .lidOnBattery?: String(localized: "Closed lid let go after 30 minutes on battery.")
        case .conflict?: String(localized: "Closed lid let go: another app turned sleep back on.")
        case .timeCap?: String(localized: "Let go after one day awake.")
        case .helperUnavailable?: String(localized: "Awake, but the admin helper did not answer, so a closed lid sleeps.")
        case nil: nil
        }
    }

    // MARK: advanced

    @ViewBuilder private func advanced(_ phone: PhoneService) -> some View {
        SettingsRow("Reset link", footnote: "Makes a new key for the link to your iPhones and disconnects them. They trust it again by themselves once iCloud Keychain has synced.") {
            Button("Reset…", role: .destructive) { confirmingReset = true }
        }
        SettingsRow("Delete from iCloud", footnote: "Removes Rick's chats, memory and settings from iCloud. This Mac keeps its own copy, and syncing starts again while the link is on.") {
            Button("Delete…", role: .destructive) { confirmingErase = true }
        }
        if let check { diagnosis(check) } else { Text("Reconnect to check iCloud, presence and your iPhone.").settingsFootnote() }
    }

    @ViewBuilder private func diagnosis(_ check: PhoneService.Check) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            switch check.account {
            case nil: StatusLabel(text: "iCloud account: signed in", tone: .success)
            case .noAccount?: StatusLabel(text: "iCloud account: not signed in. Sign in to iCloud in System Settings.", tone: .warning)
            case .restricted?: StatusLabel(text: "iCloud account: restricted on this Mac.", tone: .warning)
            case .couldNotDetermine?, .temporarilyUnavailable?: StatusLabel(text: "iCloud account: not answering. Try again in a moment.", tone: .warning)
            case .disabled?: StatusLabel(text: "iCloud account: sync is off in this build.", tone: .warning)
            }
            switch check.environment {
            case .production?: StatusLabel(text: "iCloud environment: Production")
            case .development?: StatusLabel(text: "iCloud environment: Development. An iPhone from TestFlight or the App Store uses Production and cannot see this Mac.", tone: .warning)
            case nil: StatusLabel(text: "iCloud environment: unknown")
            }
            if let error = check.syncError { StatusLabel(text: "Last sync error: \(error)", tone: .error) }
            switch check.sent {
            case .saved?: StatusLabel(text: "Presence sent just now", tone: .success)
            case .conflict?: StatusLabel(text: "Presence sent. A newer copy on iCloud won and will sync back.")
            case .failed(let reason)?: StatusLabel(text: "Presence not sent: \(reason)", tone: .warning)
            case nil: StatusLabel(text: "Presence not sent. The link is not running.", tone: .warning)
            }
            if check.sent != .saved {
                if check.presenceQueued { StatusLabel(text: "Presence is waiting in the send queue.", tone: .warning) }
                if let written = check.presenceWrittenAt { StatusLabel(text: "Last presence written \(written.formatted(.relative(presentation: .named)))") }
            }
            if check.phones > 0 {
                StatusLabel(text: "iPhone presence found on this Mac", tone: .success)
            } else {
                StatusLabel(text: check.account == nil
                            ? "No iPhone presence yet. Open Rick on your iPhone with this iCloud account, then reconnect again."
                            : "No iPhone presence yet.", tone: .warning)
            }
        }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("Your iPhone asks for work in its chat. This Mac runs it with the same tools and approvals as the notch, and the iPhone shows the steps.")
            Text("Approvals can be answered on the iPhone, and only to allow once. The Mac stays in charge: it decides, and it can answer first.")
            Text("When you are away, what you chose above goes to your iPhone.")
            Text("Nothing runs and nothing is uploaded while the link is off.")
        }.settingsFootnote(.rickTextSecondary)
    }
}
