import AVFoundation
import RDesign
import Speech
import SwiftUI
import UIKit
import UserNotifications

/// Voice and notifications, each asked for only by its own button, with the reason beside it. Nothing here is needed to chat.
struct VoiceStep: View {
    let openRickSettings: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var microphone = AVAudioApplication.shared.recordPermission
    @State private var speech = SFSpeechRecognizer.authorizationStatus()
    @State private var notifications: UNAuthorizationStatus?
    @State private var download: Double?
    @State private var speechUnavailable = false

    private var talkAllowed: Bool { microphone == .granted && speech == .authorized }
    private var talkDenied: Bool { microphone == .denied || speech == .denied || speech == .restricted }
    private var notificationsAllowed: Bool { [.authorized, .provisional, .ephemeral].contains(notifications) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            card("Talk to Rick", symbol: "mic",
                 detail: "Hold a conversation by voice, or dictate a message. What you say is turned into text on this iPhone and sent as a message.",
                 tone: talkAllowed ? .success : talkDenied ? .warning : .neutral,
                 status: talkAllowed ? "On" : talkDenied ? "Off in iOS" : "Not asked yet") {
                if let download {
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        Text("Getting speech ready for your language…").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                        ProgressView(value: download)
                    }
                } else if speechUnavailable {
                    Text("On-device speech is not available for your language on this iPhone.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
                if !talkAllowed && !talkDenied {
                    action("Allow microphone and speech") { await allowTalk() }
                } else if talkDenied {
                    iOSSettings(UIApplication.openSettingsURLString)
                }
            }
            card("Notifications", symbol: "bell.badge",
                 detail: "Approvals, questions and finished work from your Mac, and Rick's replies while the app is closed.",
                 tone: notificationsAllowed ? .success : notifications == .denied ? .warning : .neutral,
                 status: notificationsAllowed ? "On" : notifications == .denied ? "Off in iOS" : "Not asked yet") {
                if notifications == .notDetermined {
                    action("Allow notifications") { await allowNotifications() }
                } else if notifications == .denied {
                    iOSSettings(UIApplication.openNotificationSettingsURLString)
                }
            }
            Button(action: openRickSettings) { Text("Open Rick settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                .buttonStyle(.rick(.ghost))
                .foregroundStyle(Color.rickLink)
                .accessibilityHint(Text("Finishes setup and opens Settings"))
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            microphone = AVAudioApplication.shared.recordPermission
            speech = SFSpeechRecognizer.authorizationStatus()
            notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }
    }

    private func card(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey, tone: RickTone, status: LocalizedStringKey,
                      @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickFact(symbol: symbol, title: title, detail: detail)
            Label(status, systemImage: tone.symbol).font(.rickCaptionMedium).foregroundStyle(tone.color)
            actions()
        }
        .rickCard(.tile)
    }

    private func action(_ title: LocalizedStringKey, run: @escaping () async -> Void) -> some View {
        Button { Task { await run() } } label: { Text(title).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
            .buttonStyle(.rick(.secondary))
    }

    private func iOSSettings(_ url: String) -> some View {
        Button { if let url = URL(string: url) { openURL(url) } } label: { Text("Open iOS Settings").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
            .buttonStyle(.rick(.secondary))
    }

    private func allowTalk() async {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
            }
        }
        if AVAudioApplication.shared.recordPermission == .undetermined { _ = await AVAudioApplication.requestRecordPermission() }
        microphone = AVAudioApplication.shared.recordPermission
        if talkAllowed { await prefetchSpeech() }
    }

    private func allowNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Voice conversations download Apple's on-device speech model on first use; doing it here, on the person's yes, makes the first conversation start at once.
    private func prefetchSpeech() async {
        defer { download = nil }
        do { try await SpeechListener.prefetch(locale: .current) { download = $0 } } catch { speechUnavailable = true }
    }
}
