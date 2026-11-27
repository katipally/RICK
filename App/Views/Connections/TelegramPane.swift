import RTools
import ServiceManagement
import SwiftUI

/// Connections > Telegram: the bot Rick answers on, from pasting its token to pairing with the owner's phone.
struct TelegramPane: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var token = ""
    @State private var working = false
    @State private var failed = false
    @State private var lid = LidHelperControl()

    var body: some View {
        if let telegram = core.telegram {
            SettingsPage {
                SettingsSection("Telegram") { content(telegram) }
                if core.settingsFile.value.telegramEnabled { SettingsSection("Stay reachable") { reachable(telegram) } }
                SettingsDisclosure("How it works") { guide }
            }
        }
    }

    @ViewBuilder private func content(_ telegram: TelegramService) -> some View {
        let config = telegram.config.value
        if !core.settingsFile.value.telegramEnabled || telegram.status == .revoked { setup(telegram) }
        else if config.isPaired { connected(telegram, config) }
        else { pairing(telegram, config) }
    }

    private func setup(_ telegram: TelegramService) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if telegram.status == .revoked {
                StatusLabel(text: "\(telegram.problem ?? String(localized: "Telegram refused the token. Paste a new one."))", tone: .error)
            } else {
                Text("Talk to Rick from your phone. Same tools and approvals as the notch.").settingsFootnote(.rickTextSecondary)
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    step(1) {
                        if let url = URL(string: "https://t.me/BotFather") { Link("Open @BotFather in Telegram", destination: url) }
                    }
                    step(2) { Text("Send /newbot and pick a name") }
                    step(3) { Text("Copy the token and paste it here") }
                }
            }
            HStack(spacing: RickSpacing.sm) {
                SecureField("Bot token", text: $token).rickField().onSubmit { connect(telegram) }
                Button(failed || telegram.status == .revoked ? LocalizedStringKey("Try again") : "Connect") { connect(telegram) }
                    .disabled(working || token.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func step<Content: View>(_ number: Int, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
            Text("\(number).").monospacedDigit().foregroundStyle(Color.rickTextSecondary)
            content()
        }.font(.rickCaption)
    }

    @ViewBuilder private func pairing(_ telegram: TelegramService, _ config: TelegramConfig) -> some View {
        let bot = config.botUsername.map { "@\($0)" } ?? String(localized: "your bot")
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            switch telegram.status {
            case .pairing(let code, let until):
                Text("From your phone, send this code to \(bot) within \(Text(timerInterval: Date.now...max(until, .now), countsDown: true)). Anyone without it is ignored.").settingsFootnote(.rickTextSecondary)
                Text(code).font(.rickDisplay).monospacedDigit().foregroundStyle(Color.rickTextPrimary).textSelection(.enabled)
                    .accessibilityLabel(Text("Pairing code \(code.map { String($0) }.joined(separator: " "))"))
                if let name = config.botUsername, let url = URL(string: "https://t.me/\(name)?start=\(code)") { Link("Open \(bot) with the code", destination: url).font(.rickCaption) }
            case .confirming(let user):
                Text("Pair with this Telegram account? It gets the same tools as the notch, including the shell and computer use.").settingsFootnote(.rickTextSecondary)
                SettingsRow("Name") { Text(user.displayName.isEmpty ? String(localized: "No name") : user.displayName).font(.rickBody).multilineTextAlignment(.trailing) }
                SettingsRow("Username") { Text(user.username.map { "@\($0)" } ?? String(localized: "None")).font(.rickBody).textSelection(.enabled) }
                SettingsRow("Telegram ID") { Text(String(user.id)).font(.rickMono).textSelection(.enabled) }
                Text("If this is not you, decline: someone else has the code.").settingsFootnote()
                HStack(spacing: RickSpacing.sm) {
                    Button("Pair") { report.attempt { try telegram.acceptPairing() } }
                    Button("Decline", role: .destructive) { telegram.declinePairing() }
                }
            case .pairingEnded(let ending):
                switch ending {
                case .expired: StatusLabel(text: "The pairing code expired.", tone: .warning)
                case .tooManyWrong: StatusLabel(text: "Too many wrong codes were sent, so that code no longer works.", tone: .warning)
                case .declined: StatusLabel(text: "Declined. That account was not paired.", tone: .warning)
                }
                Button("New code") { telegram.newCode() }
            default:
                status(telegram)
            }
            Button("Cancel") { report.perform { await telegram.disable() } }
        }
    }

    @ViewBuilder private func connected(_ telegram: TelegramService, _ config: TelegramConfig) -> some View {
        SettingsRow("Status") { status(telegram) }
        if let bot = config.botUsername { SettingsRow("Bot") { Text("@\(bot)").font(.rickBody).textSelection(.enabled) } }
        SettingsRow("Paired with", footnote: "Only this person, in this chat, can talk to Rick. Anyone else is ignored.") { Text(config.ownerName ?? String(localized: "paired")).font(.rickBody) }
        Text("When you are away, meaning your screen is locked or you have been idle for 10 minutes with the notch closed, task results and a few suggestions come here.").settingsFootnote()
        HStack(spacing: RickSpacing.sm) {
            Button("Unpair") { report.perform { await telegram.unpair() } }
            Button("Disconnect", role: .destructive) { report.perform { await telegram.disable() } }
        }
    }

    @ViewBuilder private func status(_ telegram: TelegramService) -> some View {
        switch telegram.status {
        case .connected: StatusLabel(text: "Connected", tone: .success)
        case .pairing: StatusLabel(text: "Waiting for the pairing code", tone: .warning)
        case .confirming: StatusLabel(text: "Waiting for you to confirm the account", tone: .warning)
        case .pairingEnded: StatusLabel(text: "Not paired", tone: .warning)
        case .offline: StatusLabel(text: "Offline, retrying", tone: .warning)
        case .conflict: StatusLabel(text: "\(telegram.problem ?? String(localized: "Another program is using this bot"))", tone: .error)
        case .revoked: StatusLabel(text: "\(telegram.problem ?? String(localized: "Telegram refused the token. Paste a new one."))", tone: .error)
        case .keeperDown:
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                StatusLabel(text: "Keeper not running", tone: .warning)
                if KeeperControl.needsApproval { Button("Approve in System Settings") { SMAppService.openSystemSettingsLoginItems() } }
            }
        case .connecting, .off: StatusLabel(text: "Connecting", tone: .neutral)
        }
    }

    @ViewBuilder private func reachable(_ telegram: TelegramService) -> some View {
        let settings = core.settingsFile.value, kept = telegram.hub.status
        SettingsToggle("Keep this Mac awake for Telegram", footnote: "Rick Keeper holds the Mac awake so your phone gets answers, even when Rick is not open.",
                       isOn: Binding(get: { settings.stayReachable }, set: { on in report.attempt { try core.settingsFile.update { $0.stayReachable = on }; if on { telegram.hub.push(.rearm) } } }))
        SettingsToggle("Lid closed on battery", footnote: "Keeps answering with the lid shut. Needs the admin helper below.",
                       isOn: Binding(get: { settings.lidAwake }, set: { on in report.attempt { try core.settingsFile.update { $0.lidAwake = on } } })).disabled(lid.state != .ready)
        helper
        if let kept {
            if let line = kept.holdLine { StatusLabel(text: "\(line)", tone: kept.isHolding ? .success : .warning) }
            if settings.lidAwake { StatusLabel(text: kept.lidAwake ? "Lid closed stays awake" : "Lid closed hold is not active", tone: kept.lidAwake ? .success : .neutral) }
        } else {
            StatusLabel(text: "Keeper not running", tone: .warning)
        }
        Text("Pauses at 20% battery, in Low Power Mode, or after 8 hours. Plugged in, battery level does not pause it.").settingsFootnote()
        Text("A locked Mac still answers Telegram, but cannot use apps on screen until unlocked.").settingsFootnote()
    }

    private var helper: some View {
        SettingsRow("Admin helper", footnote: "Asks for your password once, in System Settings.") {
            switch lid.state {
            case .notInstalled: Button("Install") { lid.install() }
            case .needsApproval: Button("Approve in System Settings") { lid.openSystemSettings() }
            case .ready:
                HStack(spacing: RickSpacing.sm) {
                    StatusLabel(text: "Ready", tone: .success)
                    Button("Remove") { report.perform { await lid.uninstall(); try core.settingsFile.update { $0.lidAwake = false } } }
                }
            case .failed(let message):
                VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                    StatusLabel(text: "\(message)", tone: .error)
                    Button("Try again") { lid.install() }
                }
            }
        }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("Messages run as normal Rick turns with the same tools, including computer use, and land in your current chat marked \"From Telegram\".")
            Text("Approvals arrive as Allow and Deny buttons, and only allow once. When the cancel countdown is on in Settings, sends and deletions you already allowed wait 12 seconds with a Stop button.")
            Text("Commands: /stop, /status and /tasks. Photos, documents and voice notes work. Rick replies in text and photos.")
            Text("When you are away (screen locked, or idle 10 minutes with the notch closed), task results and up to 3 suggestions a day come to Telegram.")
            Text("Pairing needs the code shown here and your confirmation on this Mac. Rick then only answers that account, in that private chat. Unpair to change it.")
            Text("If the Mac sleeps, Telegram holds your messages for up to 24 hours. Ones older than 15 minutes ask you to reply go first.")
            Text("The token is in your Keychain. Telegram bot chats are not end-to-end encrypted, so keep secrets out of them.")
        }.settingsFootnote(.rickTextSecondary)
    }

    private func connect(_ telegram: TelegramService) {
        let pasted = token
        working = true
        report.perform {
            defer { working = false }
            do { try await telegram.save(token: pasted) } catch { failed = true; throw error }
            token = ""
            failed = false
        }
    }
}
