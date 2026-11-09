import RTimeline
import SwiftUI

/// The Time Travel tab: what was on the screen, searched or scrubbed, the meetings Rick recorded, and what Rick remembers.
struct TimeTravelTabView: View {
    @Bindable var core: RickCore
    @Bindable var ui: TimeTravelUIState
    /// Puts the frame in the composer and goes to Chat.
    var onAsk: (FrameAttachment.Source) -> Void
    @State private var report = SettingsReport()

    var body: some View {
        VStack(spacing: RickSpacing.md) {
            RickSegmented(label: "Time Travel section", options: TimeTravelSection.allCases, selection: $ui.section, title: \.label)
            SettingsBanner(report: report)
            switch ui.section {
            case .timeline, .search: screen
            case .meetings: MeetingsPane(core: core)
            case .memory:
                SettingsPage {
                    ScreenMemorySuggestions(core: core, icons: ui.timeline?.icons, onShow: { ui.open(frame: $0.frameID, at: $0.time) })
                    MemorySettingsView(core: core)
                }
            }
        }
        .environment(\.settingsReport, report)
        .task(id: core.timelineStore.map(ObjectIdentifier.init)) {
            ui.attach(core.timelineStore, meetingRanges: { await core.meetings?.ranges(in: $0) ?? [] },
                      siteIcons: { FaviconPolicy(settings: core.settingsFile.value, ownBundleID: Bundle.main.bundleIdentifier) })
        }
        .task {
            guard let service = core.timelineService else { return }
            for await status in service.statusUpdates() { ui.status = status }
        }
    }

    @ViewBuilder private var screen: some View {
        if core.timelineStore == nil {
            RickEmptyState(symbol: "exclamationmark.triangle", title: "Time Travel isn’t available", message: "Rick couldn’t open its timeline. Restart Rick to try again.")
        } else if !core.settingsFile.value.timelineEnabled {
            TimeTravelOffView(core: core)
        } else {
            VStack(spacing: RickSpacing.sm) {
                TimeTravelBanner(core: core, status: ui.status)
                if ui.section == .timeline, let timeline = ui.timeline {
                    TimelinePane(model: timeline, status: ui.status, retentionDays: core.settingsFile.value.timelineRetentionDays, onAsk: onAsk,
                                 policy: FrameAttachPolicy(settings: core.settingsFile.value, ownBundleID: Bundle.main.bundleIdentifier),
                                 onSearchApp: searchApp, onExclude: exclude, onRemove: remove)
                } else if ui.section == .search, let search = ui.search {
                    TimeTravelSearchView(model: search, onOpen: ui.open)
                }
            }
        }
    }
}
