import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

private let loginItemsPane = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!

/// Setup's questions about changes outside Rick: start at login, the `rick` command and the iPhone link. Each waits for a yes; Not now, Done or closing setup leaves the Mac as it was.
struct StartupQuestions: View {
    let core: RickCore

    var body: some View {
        SettingsSection {
            LoginQuestion()
            CommandQuestion(core: core)
            PhoneQuestion(core: core)
        }
        SettingsSection("Open Rick later") {
            Text("Hover over the notch or click it, or choose Open Rick from the Rick icon in the menu bar.").settingsFootnote(.rickTextSecondary)
        }
    }
}

/// The same switch as Settings > Connections > iPhone: the setting, then the keeper that holds the Mac awake for the phone.
private struct PhoneQuestion: View {
    let core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var declined = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            OnboardingFact(symbol: "iphone", title: "Take work from my iPhone",
                           detail: "Your iPhone can ask this Mac to do things and answer its approvals. Both devices need the same iCloud account.")
            if core.settingsFile.value.phoneEnabled {
                StatusLabel(text: "On", tone: .success)
            } else if declined {
                StatusLabel(text: "Off")
            } else {
                HStack(spacing: RickSpacing.sm) {
                    Spacer(minLength: 0)
                    Button("Not now") { declined = true }.accessibilityLabel("Not now: do not take work from my iPhone")
                    Button("Turn on") { report.perform { try core.settingsFile.update { $0.phoneEnabled = true }; await KeeperControl.ensureRegistered() } }
                        .accessibilityLabel("Turn on taking work from my iPhone")
                }
                .buttonStyle(.rick(.secondary, size: .compact))
            }
        }
    }
}

private struct LoginQuestion: View {
    @Environment(\.settingsReport) private var report
    @Environment(\.notchHost) private var host
    @State private var status = LoginItem.status
    @State private var declined = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            OnboardingFact(symbol: "power", title: "Start Rick at login",
                           detail: "Rick opens when you log in, and opens again if it quits unexpectedly, so reminders, routines and your iPhone keep working.")
            switch status {
            case .on: StatusLabel(text: "On", tone: .success)
            case .needsApproval: LoginApproval(open: { openPane(loginItemsPane, host: host) })
            case .missing: StatusLabel(text: "This copy of Rick cannot start at login.", tone: .warning)
            case .off where declined: StatusLabel(text: "Off")
            case .off:
                HStack(spacing: RickSpacing.sm) {
                    Spacer(minLength: 0)
                    Button("Not now") { declined = true }.accessibilityLabel("Not now: do not start Rick at login")
                    Button("Turn on") { report.perform { try await LoginItem.set(true); status = LoginItem.status } }
                        .accessibilityLabel("Turn on start at login")
                }
                .buttonStyle(.rick(.secondary, size: .compact))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in status = LoginItem.status }
    }
}

private struct CommandQuestion: View {
    let core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            OnboardingFact(symbol: "terminal", title: "Install the rick command line tool",
                           detail: "Use Rick from Terminal. Rick links ~/.local/bin/rick and, if your shell does not look there yet, adds one marked line to ~/.zprofile. Turning it off removes both.")
            if working {
                HStack(spacing: RickSpacing.sm) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Installing…").settingsFootnote(.rickTextSecondary)
                }
                .accessibilityElement(children: .combine)
            } else if CommandLineTool.isInstalled() {
                StatusLabel(text: "Installed", tone: .success)
            } else if core.settingsFile.value.commandLineTool == false {
                StatusLabel(text: "Not installed")
            } else {
                HStack(spacing: RickSpacing.sm) {
                    Spacer(minLength: 0)
                    Button("Not now") { answer(false) }.accessibilityLabel("Not now: do not install the rick command")
                    Button("Install") { answer(true) }.accessibilityLabel("Install the rick command line tool")
                }
                .buttonStyle(.rick(.secondary, size: .compact))
            }
        }
    }

    private func answer(_ on: Bool) {
        working = on
        report.perform {
            defer { working = false }
            try await core.setCommandLineTool(on)
        }
    }
}

private struct LoginApproval: View {
    let open: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            StatusLabel(text: "Waiting for your approval in System Settings > General > Login Items.", tone: .warning)
            Spacer(minLength: 0)
            Button("Open System Settings", action: open).buttonStyle(.rick(.secondary, size: .compact))
                .accessibilityLabel("Open Login Items in System Settings")
        }
    }
}

/// Settings > General > Startup: both answers from setup, reversible. Each switch shows what is true on this Mac, not only what was chosen.
struct StartupSettings: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var login = LoginItem.status
    @State private var installing = false

    var body: some View {
        SettingsToggle("Start Rick at login", footnote: "Rick opens when you log in, and opens again if it quits unexpectedly.",
                       isOn: Binding(get: { login == .on || login == .needsApproval }, set: { on in report.perform { try await LoginItem.set(on); login = LoginItem.status } }))
            .disabled(login == .missing)
        if login == .needsApproval { LoginApproval(open: { SMAppService.openSystemSettingsLoginItems() }) }
        if login == .missing { StatusLabel(text: "This copy of Rick cannot start at login.", tone: .warning) }
        SettingsToggle("Rick command line tool", footnote: "Links ~/.local/bin/rick and, if your shell does not look there yet, adds one marked line to ~/.zprofile. Off removes both and nothing else.",
                       isOn: Binding(get: { CommandLineTool.isInstalled() }, set: { on in
                           installing = true
                           report.perform { defer { installing = false }; try await core.setCommandLineTool(on) }
                       }))
            .disabled(installing)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login = LoginItem.status }
    }
}

/// Under the notification switch: when macOS blocks Rick's banners, says so with the way to the pane. Only reads; Rick asks on its first background task.
struct NotificationAccessNote: View {
    @State private var blocked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if blocked {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    StatusLabel(text: "macOS blocks Rick's notifications, so task updates show only in the notch.", tone: .warning)
                    Spacer(minLength: 0)
                    Button("Open System Settings") { NSWorkspace.shared.open(Self.pane) }.buttonStyle(.rick(.secondary, size: .compact))
                        .accessibilityLabel("Open Notifications in System Settings")
                }
                .padding(.top, RickSpacing.md)
            }
        }
        .task { await read() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await read() } }
    }

    private static let pane = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!

    private func read() async {
        blocked = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }
}
