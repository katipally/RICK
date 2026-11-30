import RComputer
import RHome
import RSync
import ServiceManagement
import SwiftUI

/// Connections > iPhone: lets your iPhone hand this Mac work through iCloud, and shows how that link stands.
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
                SettingsSection("iPhone") { link(phone, enabled: enabled) }
                if enabled {
                    SettingsSection("Your iPhones") { devices(phone) }
                    SettingsSection("Stay reachable") { reachable(phone) }
                    SettingsSection("Link") { linkReset(phone) }
                    SettingsSection("iCloud") { icloud(phone) }
                }
                SettingsDisclosure("How it works") { guide }
            }
            .task(id: phone.link) { phones = enabled ? await phone.phones() : [] }
        }
    }

    @ViewBuilder private func link(_ phone: PhoneService, enabled: Bool) -> some View {
        SettingsToggle("Take work from my iPhone", footnote: "Your iPhone can ask this Mac to do things and answer its approvals. Both devices need the same iCloud account.",
                       isOn: Binding(get: { enabled }, set: { on in report.perform { try core.settingsFile.update { $0.phoneEnabled = on }; await keeper(on) } }))
        if enabled {
            status(phone)
            if !phone.linkSharesTrust { StatusLabel(text: "iPhone can't reach this Mac: iCloud Keychain sharing unavailable in this build", tone: .warning) }
        }
        SettingsRow("Reconnect iPhone", footnote: "Turns iPhone access on, sends this Mac's status to iCloud now and checks whether your iPhone has shown up.") {
            HStack(spacing: RickSpacing.xs) {
                if reconnecting { ProgressView().controlSize(.small) }
                Button("Reconnect") { reconnect(phone, enabled: enabled) }.disabled(reconnecting)
            }
        }
        if unanswered { StatusLabel(text: "iCloud did not answer. Check your connection and try again.", tone: .warning) }
        if let check { diagnosis(check) }
    }

    private func reconnect(_ phone: PhoneService, enabled: Bool) {
        guard !reconnecting else { return }
        reconnecting = true
        report.perform {
            defer { reconnecting = false }
            if !enabled { try core.settingsFile.update { $0.phoneEnabled = true }; await keeper(true) }
            let found = await withTimeout(.seconds(25)) { await phone.reconnect() }
            unanswered = found == nil
            check = found
            phones = await phone.phones()
        }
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

    /// The keeper holds the Mac awake for the iPhone, so it runs while the link is on.
    private func keeper(_ on: Bool) async {
        if on { await KeeperControl.ensureRegistered() } else { await KeeperControl.unregister() }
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

    @ViewBuilder private func devices(_ phone: PhoneService) -> some View {
        if phones.isEmpty {
            Text("No iPhone has connected yet. Open Rick on your iPhone and sign in with this iCloud account.").settingsFootnote()
        } else {
            ForEach(phones) { device in
                SettingsRow(LocalizedStringKey(device.name)) { Text("Seen \(device.seen.formatted(.relative(presentation: .named)))").font(.rickBody) }
            }
        }
    }

    @ViewBuilder private func reachable(_ phone: PhoneService) -> some View {
        let settings = core.settingsFile.value
        SettingsToggle("Keep this Mac awake on power and battery", footnote: "Rick Keeper holds the Mac awake so your iPhone gets answers, even when Rick is not open. On battery it stops at 30%, when the Mac is hot, or after 2 hours.",
                       isOn: Binding(get: { settings.stayReachable }, set: { on in report.perform { await phone.applyMacPreference(stayReachable: on, lidAwake: nil) } }))
        SettingsToggle("Keep awake with the lid closed", footnote: "Needs the admin helper below.",
                       isOn: Binding(get: { settings.lidAwake }, set: { on in report.perform { await phone.applyMacPreference(stayReachable: nil, lidAwake: on) } })).disabled(lid.state != .ready)
        LidHelperRow(lid: lid)
        if KeeperControl.needsApproval { Button("Approve Rick Keeper in System Settings") { SMAppService.openSystemSettingsLoginItems() } }
    }

    private func linkReset(_ phone: PhoneService) -> some View {
        SettingsRow("Reset link", footnote: "Makes a new key for the link to your iPhones and disconnects them. They trust it again by themselves once iCloud Keychain has synced.") {
            if confirmingReset {
                HStack(spacing: RickSpacing.sm) {
                    Button("Reset", role: .destructive) { confirmingReset = false; report.perform { try await phone.resetLink() } }
                    Button("Cancel") { confirmingReset = false }
                }
            } else {
                Button("Reset…", role: .destructive) { confirmingReset = true }
            }
        }
    }

    private func icloud(_ phone: PhoneService) -> some View {
        SettingsRow("Delete from iCloud", footnote: "Removes Rick's chats, memory and settings from iCloud. This Mac keeps its own copy, and syncing starts again while the link is on.") {
            if confirmingErase {
                HStack(spacing: RickSpacing.sm) {
                    Button("Delete", role: .destructive) { confirmingErase = false; report.perform { try await phone.eraseFromICloud() } }
                    Button("Cancel") { confirmingErase = false }
                }
            } else {
                Button("Delete…", role: .destructive) { confirmingErase = true }
            }
        }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("Your iPhone asks for work in its chat. This Mac runs it with the same tools and approvals as the notch, and the iPhone shows the steps.")
            Text("Approvals can be answered on the iPhone, and only to allow once. The Mac stays in charge: it decides, and it can answer first.")
            Text("When you are away (screen locked, or idle 10 minutes with the notch closed), questions from tasks and up to 3 suggestions a day go to your iPhone.")
            Text("Nothing runs and nothing is uploaded while the link is off.")
        }.settingsFootnote(.rickTextSecondary)
    }
}
