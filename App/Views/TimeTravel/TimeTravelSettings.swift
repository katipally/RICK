import AppKit
import RHome
import SwiftUI
import UniformTypeIdentifiers

/// Everything that governs what Time Travel keeps, shown from the gear in the Time Travel tab.
struct TimeTravelSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        let settings = core.settingsFile.value
        SettingsSection("Time Travel") {
            SettingsToggle("Remember my screen",
                           footnote: "Rick keeps screenshots of what you do and the text on them, only on this Mac, so you can scroll back and search. It skips password managers, banks and private windows, and blanks card numbers, keys and passwords from the text.",
                           isOn: Binding(get: { settings.timelineEnabled }, set: { value in
                               report.attempt { try core.setTimelineEnabled(value) }
                               if value, SystemAccess.screenRecording.status != .allowed { Task { await SystemAccess.screenRecording.request() } }
                           }))
            SettingsToggle("Pause", footnote: "Stops capturing until you turn this off. It stays paused after Rick restarts.",
                           isOn: Binding(get: { settings.timelinePaused }, set: { value in report.attempt { try core.setTimelinePaused(value) } }))
            SettingsToggle("Hide email addresses in captured text", footnote: "Screenshots still show them.",
                           isOn: Binding(get: { settings.timelineRedactEmails }, set: { value in report.attempt { try core.setTimelineRedactEmails(value) } }))
            SettingsToggle("Show website icons",
                           footnote: "Rick asks each site you browsed for its own icon, over https and never through a third-party service, so that site sees a request from this Mac. Off: the browser's icon shows instead.",
                           isOn: Binding(get: { settings.timelineSiteIcons }, set: { value in report.attempt { try core.setTimelineSiteIcons(value) } }))
            SettingsToggle("Summarize my screen by the hour",
                           footnote: "Summaries are made on this Mac by Apple's on-device model.",
                           isOn: Binding(get: { settings.timelineDigest }, set: { value in report.attempt { try core.setTimelineDigest(value) } }))
            SettingsToggle("Describe screenshots on this Mac",
                           footnote: "Apple's on-device model looks at occasional screenshots of windows with little text, like video or design apps, to make Time Travel searchable. Nothing leaves this Mac. Needs the summaries above.",
                           isOn: Binding(get: { settings.timelineCaptions }, set: { value in report.attempt { try core.setTimelineCaptions(value) } }))
                .disabled(!settings.timelineDigest)
            SettingsRow("Capture effort", footnote: "Automatic follows the power source, Low Power Mode and how hot the Mac is. Performance captures most often and keeps sharper screenshots. Saver captures least and keeps smaller ones. A hot Mac also pauses text reading from images and compacts in smaller steps.") {
                SettingsMenu(selection: Binding(get: { settings.timelinePowerProfile }, set: { value in report.attempt { try core.setTimelinePowerProfile(value) } }),
                             options: TimelinePowerProfile.allCases, title: Self.title)
            }
            SettingsToggle("Let cloud models search my screen history",
                           footnote: "Off: when a chat could be answered by Apple's Private Cloud Compute or a cloud provider, Rick keeps the timeline tools out of it. On: those chats can use them, and each read asks you first. Anything the tools already returned in a chat is sent along if you later switch it to a cloud model.",
                           footnoteColor: settings.timelineCloudAccess ? .rickWarning : .rickTextTertiary,
                           isOn: Binding(get: { settings.timelineCloudAccess }, set: { value in report.attempt { try core.setTimelineCloudAccess(value) } }))
            SettingsToggle("Offer to record meetings",
                           footnote: "When a call starts in Zoom, Teams, FaceTime, Meet and similar apps, Rick asks before it records, every time. It records your microphone and the call app's sound, then writes a transcript, a summary and action items on this Mac. macOS asks for Microphone access now and for System Audio Recording the first time a meeting records.",
                           isOn: Binding(get: { settings.meetingsEnabled }, set: { value in
                               report.attempt { try core.setMeetingsEnabled(value) }
                               if value, SystemAccess.microphone.status != .allowed { Task { await SystemAccess.microphone.request() } }
                           }))
            if settings.meetingsEnabled {
                SettingsRow("A meeting recorded only my side", footnote: "Allow Rick under Screen & System Audio Recording in System Settings, then record the next meeting.") {
                    Button("Open System Settings") { NSWorkspace.shared.open(SystemAccess.systemAudio.settings) }
                }
            }
            excluded(settings.timelineExcludedApps)
            SettingsRow("Keep Time Travel screens for", footnote: "Older screenshots and the text read from them are deleted.") {
                SettingsMenu(selection: Binding(get: { settings.timelineRetentionDays }, set: { value in report.attempt { try core.setTimelineRetentionDays(value) } }),
                             options: [3, 7, 14, 30, 60], title: DataSettingsView.days)
            }
            SettingsRow("Keep meetings for", footnote: "Older recordings, transcripts, summaries and action items are deleted.") {
                SettingsMenu(selection: Binding(get: { settings.meetingsRetentionDays }, set: { value in report.attempt { try core.setMeetingsRetentionDays(value) } }),
                             options: [3, 7, 14, 30, 60], title: DataSettingsView.days)
            }
        }
    }

    @ViewBuilder private func excluded(_ apps: [String]) -> some View {
        SettingsRow("Never capture these apps", footnote: apps.isEmpty ? "Rick also skips password managers and banking apps without being told." : nil) {
            Button("Add app…", action: chooseApp)
        }
        ForEach(apps, id: \.self) { bundleID in
            let name = Self.name(of: bundleID)
            HStack(spacing: RickSpacing.md) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(name ?? bundleID).font(.rickRow).lineLimit(1)
                    if name != nil { Text(bundleID).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
                Button("Remove", role: .destructive) { report.attempt { try core.includeInTimeline(bundleID) } }
            }
        }
    }

    private static func name(of bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.deletingPathExtension().lastPathComponent
    }

    private static func title(_ profile: TimelinePowerProfile) -> String {
        switch profile {
        case .auto: String(localized: "Automatic")
        case .performance: String(localized: "Performance")
        case .balanced: String(localized: "Balanced")
        case .saver: String(localized: "Saver")
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose an app Rick should never capture.")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return report.fail(String(localized: "That app has no bundle identifier, so Rick cannot recognize its windows.")) }
            report.attempt { try core.excludeFromTimeline(bundleID) }
        }
    }
}
