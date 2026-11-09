import RTimeline
import SwiftUI

/// The Time Travel tab: what was on the screen, searched or scrubbed, the meetings Rick recorded, and what Rick remembers.
struct TimeTravelTabView: View {
    @Bindable var core: RickCore
    @Bindable var ui: TimeTravelUIState
    /// Puts the frame in the composer and goes to Chat.
    var onAsk: (FrameAttachment.Source) -> Void
    @State private var report = SettingsReport()
    @State private var showingSettings = false

    var body: some View {
        VStack(spacing: RickSpacing.md) {
            HStack(spacing: RickSpacing.sm) {
                RickSegmented(label: "Time Travel section", options: TimeTravelSection.allCases, selection: $ui.section, title: \.label)
                Button { showingSettings.toggle() } label: { Image(systemName: showingSettings ? "gearshape.fill" : "gearshape") }
                    .buttonStyle(.rick(.ghost, size: .bare)).help("Time Travel settings")
                    .accessibilityLabel("Time Travel settings").accessibilityAddTraits(showingSettings ? .isSelected : [])
            }
            SettingsBanner(report: report)
            ZStack {
                Group {
                    if showingSettings { SettingsPage { TimeTravelSettingsView(core: core) } } else { pane }
                }
                .rickSwap(showingSettings, forward: showingSettings)
            }
        }
        .environment(\.settingsReport, report)
        .onChange(of: ui.section) { showingSettings = false }
        .task(id: core.timelineStore.map(ObjectIdentifier.init)) {
            ui.attach(core.timelineStore, meetingRanges: { await core.meetings?.ranges(in: $0) ?? [] },
                      siteIcons: { FaviconPolicy(settings: core.settingsFile.value, ownBundleID: Bundle.main.bundleIdentifier) })
        }
        .task {
            guard let service = core.timelineService else { return }
            for await status in service.statusUpdates() { ui.status = status }
        }
    }

    @ViewBuilder private var pane: some View {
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
