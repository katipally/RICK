import RTimeline
import SwiftUI

/// The Timeline subtab: a day, the frame at the cursor, what it was, and the scrubber.
struct TimelinePane: View {
    let model: TimelineModel
    let status: TimelineStatus
    let retentionDays: Int
    var onAsk: (FrameAttachment.Source) -> Void
    let policy: FrameAttachPolicy
    var onSearchApp: (TimelineSegmentRow) -> Void
    var onExclude: (TimelineSegmentRow) throws -> Void
    /// Deletes what the person confirmed; the pane then reads the day again.
    var onRemove: (TimelineRemoval) async throws -> Void
    @Environment(\.settingsReport) private var report
    @State private var picking = false
    @State private var ranging = false
    @State private var pending: TimelineRemoval?

    /// How often today's tab looks for frames captured since.
    private static let refreshEvery = Duration.seconds(5)

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            dayBar
            if model.frames.isEmpty {
                if model.isLoading { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) } else { empty }
            } else {
                FramePreview(model: model)
                details
                TimelineScrubber(model: model, commands: commands)
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { removal in
            Button("Delete", role: .destructive) { Task { await remove(removal) } }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            Text(confirmMessage(removal))
        }
        .task { model.start() }
        .task(id: model.day) {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.refreshEvery)
                await model.refresh()
            }
        }
    }

    // MARK: Day

    private var dayBar: some View {
        HStack(spacing: RickSpacing.sm) {
            Button { model.step(days: -1) } label: { Image(systemName: "chevron.left").frame(minWidth: RickSize.rowIcon, minHeight: RickSize.rowIcon) }
                .disabled(!model.canStep(days: -1))
                .accessibilityLabel("Previous day")
            Button { picking = true } label: { Text(dayTitle).font(.rickRow).lineLimit(1) }
                .popover(isPresented: $picking) {
                    DatePicker("Day", selection: Binding(get: { model.day }, set: { picked in picking = false; model.show(day: picked) }), in: model.days, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .padding(RickSpacing.md)
                }
                .accessibilityHint("Chooses a day")
            Button { model.step(days: 1) } label: { Image(systemName: "chevron.right").frame(minWidth: RickSize.rowIcon, minHeight: RickSize.rowIcon) }
                .disabled(!model.canStep(days: 1))
                .accessibilityLabel("Next day")
            Spacer(minLength: 0)
            if model.isLoading { ProgressView().controlSize(.mini) }
            more
            if !model.frames.isEmpty {
                Text("\(model.frames.count) frames").font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).lineLimit(1)
            }
        }
        .buttonStyle(.rick(.ghost, size: .bare))
    }

    /// The commands for the segment at the cursor, and Delete range, for anyone who does not right-click.
    private var more: some View {
        Menu {
            ForEach(commands(model.selectedSegment)) { command in
                Button(command.title, systemImage: command.symbol, role: command.destructive ? .destructive : nil, action: command.run)
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(minWidth: RickSize.rowIcon, minHeight: RickSize.rowIcon)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .popover(isPresented: $ranging) {
            TimelineRangePicker { interval in
                ranging = false
                pending = .range(interval)
            }
        }
    }

    // MARK: Commands

    private func commands(_ segment: TimelineSegmentRow?) -> [ScrubberCommand] {
        var list: [ScrubberCommand] = []
        if let segment {
            if !segment.isGap {
                if let target = openTarget(segment) {
                    list.append(ScrubberCommand(title: target.title, symbol: "arrow.up.forward.app", image: target.icon(model.icons).sized(RickSize.rowIcon)) { open(target) })
                }
                list.append(ScrubberCommand(title: String(localized: "Search this app"), symbol: "magnifyingglass") { onSearchApp(segment) })
                list.append(ScrubberCommand(title: String(localized: "Exclude this app from Time Travel"), symbol: "eye.slash") { report.attempt { try onExclude(segment) } })
            }
            list.append(ScrubberCommand(title: String(localized: "Delete this segment"), symbol: "trash", destructive: true) { pending = .segment(segment) })
        }
        list.append(ScrubberCommand(title: String(localized: "Delete range…"), symbol: "calendar.badge.minus", destructive: true) { ranging = true })
        return list
    }

    private func openTarget(_ segment: TimelineSegmentRow?) -> OpenTarget? {
        segment.flatMap { OpenTarget.make(bundleID: $0.bundleID, appName: $0.appName, url: $0.url) }
    }

    private func open(_ target: OpenTarget) { report.perform { try await target.open() } }

    private func remove(_ removal: TimelineRemoval) async {
        do {
            try await onRemove(removal)
            model.show(day: model.day)
        } catch { report.fail(error) }
    }

    private var confirmTitle: LocalizedStringKey {
        if case .segment = pending { "Delete this segment?" } else { "Delete this range?" }
    }

    private func confirmMessage(_ removal: TimelineRemoval) -> String {
        func format(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
        switch removal {
        case .segment(let segment):
            let name = segment.isGap ? String(localized: "this gap") : segment.appName
            return String(localized: "Rick forgets the screenshots and text it kept for \(name) from \(format(segment.start)) to \(format(segment.end)). This can’t be undone.")
        case .range(let interval):
            return String(localized: "Rick forgets everything it saw from \(format(interval.start)) to \(format(interval.end)). This can’t be undone.")
        }
    }

    private var dayTitle: LocalizedStringKey {
        model.isToday ? "Today" : "\(model.day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year()))"
    }

    // MARK: Frame

    private var details: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            if let row = model.selectedRow {
                let segment = model.selectedSegment
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    if let segment {
                        SourceIcon(icons: model.icons, bundleID: segment.bundleID, site: TimelineIcons.SiteRequest(bundleID: segment.bundleID, appName: segment.appName, windowTitle: segment.windowTitle, url: segment.url))
                            .background((model.color(ofSegment: row.segmentID) ?? .clear).opacity(RickOpacity.wash), in: .rect(cornerRadius: RickRadius.chip))
                    }
                    Text(segment?.appName ?? "").font(.rickRow).lineLimit(1)
                    if let title = segment?.windowTitle, !title.isEmpty {
                        Text(title).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: RickSpacing.sm)
                    Text(row.time, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute().second())
                        .font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).lineLimit(1).layoutPriority(1)
                }
                if let url = segment?.url, !url.isEmpty {
                    Text(url).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(1).truncationMode(.middle)
                }
                ViewThatFits(in: .horizontal) {
                    actions(row, segment, titles: true)
                    actions(row, segment, titles: false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actions(_ row: TimelineFrameRow, _ segment: TimelineSegmentRow?, titles: Bool) -> some View {
        let text = model.loadedDetail?.text
        return HStack(spacing: RickSpacing.sm) {
            action("Ask Rick about this", symbol: "bubble.left", titles: titles) { ask(row, segment) }
                .disabled(model.picture == .loading)
            if let target = openTarget(segment) { openAction(target, titles: titles) }
            action("Copy text", symbol: "doc.on.doc", titles: titles) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text ?? "", forType: .string)
            }
            .disabled(text?.isEmpty != false)
            Spacer(minLength: 0)
        }
    }

    private func ask(_ row: TimelineFrameRow, _ segment: TimelineSegmentRow?) {
        let frame = model.loadedDetail
        onAsk(FrameAttachment.Source(id: row.id, time: row.time, app: frame?.app ?? segment?.appName ?? "", image: model.image, stored: model.picture != .missing, allowed: frame.map(policy.allows) ?? true))
    }

    private func openAction(_ target: OpenTarget, titles: Bool) -> some View {
        let icon = Image(nsImage: target.icon(model.icons)).resizable().scaledToFit().frame(width: RickSize.rowIcon, height: RickSize.rowIcon)
        return Button { open(target) } label: {
            if titles { Label { Text(target.title).lineLimit(1) } icon: { icon } } else { icon.accessibilityLabel(target.title) }
        }
        .buttonStyle(.rick(.secondary, size: .compact))
        .help(target.title)
        .fixedSize()
    }

    private func action(_ title: LocalizedStringKey, symbol: String, titles: Bool, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            if titles { Label(title, systemImage: symbol) } else { Image(systemName: symbol).accessibilityLabel(title) }
        }
        .buttonStyle(.rick(.secondary, size: .compact))
        .help(title)
        .fixedSize()
    }

    // MARK: Empty

    @ViewBuilder private var empty: some View {
        if model.loadFailed {
            RickEmptyState(symbol: "exclamationmark.triangle", title: "Couldn’t read the timeline", message: "Try another day, or turn Time Travel off and on in Settings.")
        } else if model.isToday {
            RickEmptyState(symbol: "film.stack", title: "Nothing captured yet", message: "\(emptyDetail)")
        } else {
            RickEmptyState(symbol: "film.stack", title: "Nothing captured this day", message: "Frames are kept for \(retentionDays) days.",
                           actionTitle: model.available == nil ? nil : "Go to the latest day", action: goLatest)
        }
    }

    private var emptyDetail: String {
        switch status {
        case .capturing: String(localized: "Rick is capturing now. The first frame shows up within a minute. Frames are kept for \(retentionDays) days.")
        case .paused: String(localized: "Capture is paused. Resume it to start remembering.")
        case .away(let reason): reason
        case .permissionMissing: String(localized: "Capture needs a permission before it can start.")
        case .off: String(localized: "Time Travel is off.")
        }
    }

    private func goLatest() {
        if let latest = model.available?.end { model.show(day: latest) }
    }
}
