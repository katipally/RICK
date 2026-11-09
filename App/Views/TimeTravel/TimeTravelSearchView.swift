import AppKit
import Observation
import RHome
import RTimeline
import SwiftUI

/// How far back a search looks.
enum TimeTravelRange: String, CaseIterable, Identifiable {
    case anytime, today, week, month
    var id: String { rawValue }

    var label: String {
        switch self {
        case .anytime: String(localized: "Any time")
        case .today: String(localized: "Today")
        case .week: String(localized: "Past 7 days")
        case .month: String(localized: "Past 30 days")
        }
    }

    func start(now: Date = .now, calendar: Calendar = .current) -> Date? {
        switch self {
        case .anytime: nil
        case .today: calendar.startOfDay(for: now)
        case .week: calendar.date(byAdding: .day, value: -7, to: now)
        case .month: calendar.date(byAdding: .day, value: -30, to: now)
        }
    }
}

/// The Search subtab's state, kept in the tab's UI state so a query survives a trip to the Timeline and back.
@MainActor @Observable
final class TimelineSearchModel {
    /// Pause after the last keystroke before a search runs.
    static let debounce = Duration.milliseconds(250)

    struct Key: Equatable {
        var query: String
        var range: TimeTravelRange
        var app: TimelineApp?
    }

    var query = ""
    var range = TimeTravelRange.anytime
    var app: TimelineApp?
    private(set) var hits: [TimelineHit] = []
    private(set) var keywordOnly = false
    private(set) var isSearching = false
    private(set) var failed = false
    private(set) var apps: [TimelineApp] = []
    @ObservationIgnored private var searched = false
    let icons: TimelineIcons
    private let store: TimelineStore

    init(store: TimelineStore, icons: TimelineIcons) {
        self.store = store
        self.icons = icons
    }

    var key: Key { Key(query: query.trimmingCharacters(in: .whitespacesAndNewlines), range: range, app: app) }
    var hasFilters: Bool { range != .anytime || app != nil }
    var isRecent: Bool { key.query.count < 3 }

    func clearFilters() { range = .anytime; app = nil }

    func loadApps() async { apps = (try? await store.apps()) ?? [] }

    /// Waits out the debounce (not for the first search, which lists what is newest), then searches; a newer key cancels this one through the task that calls it.
    func run() async {
        let key = key
        if searched { try? await Task.sleep(for: Self.debounce) }
        guard !Task.isCancelled else { return }
        searched = true
        isSearching = true
        defer { if !Task.isCancelled { isSearching = false } }
        do {
            let found = try await store.search(key.query, from: key.range.start(), to: nil, app: key.app?.bundleID, limit: 50)
            guard !Task.isCancelled else { return }
            hits = found.hits
            keywordOnly = found.keywordOnly
            failed = false
        } catch {
            guard !Task.isCancelled else { return }
            hits = []
            failed = true
        }
    }
}

struct TimeTravelSearchView: View {
    @Bindable var model: TimelineSearchModel
    var onOpen: (TimelineHit) -> Void
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            field
            filters
            results
        }
        .task { await model.loadApps() }
        .task(id: model.key) { await model.run() }
    }

    private var field: some View {
        HStack(spacing: RickSpacing.sm) {
            Image(systemName: "magnifyingglass").font(.rickCaption).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
            TextField("Search what was on your screen", text: $model.query)
                .textFieldStyle(.plain)
                .font(.rickBody)
                .foregroundStyle(Color.rickTextPrimary)
            if model.isSearching { ProgressView().controlSize(.mini) }
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.rickCaption).foregroundStyle(Color.rickTextTertiary).contentShape(Circle())
                }
                .buttonStyle(.rick(.ghost, size: .bare))
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .background(Color.rickSurface, in: .rect(cornerRadius: RickRadius.card))
    }

    private var filters: some View {
        HStack(spacing: RickSpacing.sm) {
            SettingsMenu(selection: $model.range, options: TimeTravelRange.allCases, title: \.label)
            Menu {
                Button("All apps") { model.app = nil }
                Divider()
                ForEach(model.apps) { app in Button(app.name) { model.app = app } }
            } label: {
                Text(model.app?.name ?? String(localized: "All apps")).lineLimit(1)
            }
            .menuStyle(.button)
            .fixedSize()
            Spacer(minLength: 0)
            if model.hasFilters { Button("Clear filters") { model.clearFilters() }.font(.rickCaption) }
        }
        .buttonStyle(.rick(.ghost, size: .bare))
    }

    @ViewBuilder private var results: some View {
        if model.failed {
            RickEmptyState(symbol: "exclamationmark.triangle", title: "Couldn’t search the timeline")
        } else if model.hits.isEmpty {
            if model.isSearching { Spacer(minLength: 0) } else { noResults }
        } else {
            VStack(spacing: RickSpacing.xs) {
                if model.keywordOnly {
                    Text("Matched by words only: this Mac has no sentence model for your language.")
                        .settingsFootnote()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.isRecent {
                    Text("Newest first. Type three letters or more to search.").settingsFootnote().frame(maxWidth: .infinity, alignment: .leading)
                }
                ScrollView {
                    LazyVStack(spacing: RickSpacing.xxs) {
                        ForEach(model.hits, id: \.frameID) { hit in
                            Button { onOpen(hit) } label: { SearchRow(hit: hit, icons: model.icons) }
                                .buttonStyle(.rick(.ghost, size: .bare))
                                .contextMenu { openItem(hit) }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .rickScrollEdges()
            }
        }
    }

    @ViewBuilder private func openItem(_ hit: TimelineHit) -> some View {
        if let target = OpenTarget.make(bundleID: hit.bundleID, appName: hit.app, url: hit.url) {
            Button { report.perform { try await target.open() } } label: {
                Label { Text(target.title) } icon: { Image(nsImage: target.icon(model.icons).sized(RickSize.rowIcon)) }
            }
        }
    }

    private var noResults: some View {
        VStack(spacing: RickSpacing.sm) {
            RickEmptyState(symbol: "magnifyingglass", title: model.key.query.isEmpty ? "Nothing captured yet" : "No matches",
                           message: model.key.query.isEmpty ? nil : LocalizedStringKey(summary))
            if model.hasFilters { Button("Clear filters") { model.clearFilters() }.buttonStyle(.rick(.secondary, size: .compact)) }
        }
    }

    /// The query and the filters in effect, so an empty result says what it looked for.
    private var summary: String {
        var parts = ["“\(model.key.query)”"]
        if model.range != .anytime { parts.append(model.range.label) }
        if let app = model.app { parts.append(app.name) }
        return parts.joined(separator: " · ")
    }
}

private struct SearchRow: View {
    let hit: TimelineHit
    let icons: TimelineIcons

    var body: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            SourceIcon(icons: icons, bundleID: hit.bundleID, site: TimelineIcons.SiteRequest(bundleID: hit.bundleID, appName: hit.app, windowTitle: hit.windowTitle, url: hit.url))
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text(hit.windowTitle.isEmpty ? hit.app : hit.windowTitle).font(.rickRow).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                    Spacer(minLength: RickSpacing.xs)
                    Text(hit.time, format: .dateTime.day().month(.abbreviated).hour().minute())
                        .font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).lineLimit(1).layoutPriority(1)
                }
                if !hit.windowTitle.isEmpty {
                    Text(hit.app).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(1)
                }
                if !hit.snippet.isEmpty {
                    Text(Self.marked(hit.snippet)).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(2).multilineTextAlignment(.leading)
                }
            }
        }
        .padding(RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this moment in the Timeline")
    }

    /// The snippet with each match, which search wraps in U+0001 and U+0002, set in the primary color and bold.
    static func marked(_ snippet: String) -> AttributedString {
        var result = AttributedString(), matched = false
        for piece in snippet.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\u{1}" || $0 == "\u{2}" }).enumerated() {
            var run = AttributedString(piece.element.replacing("\n", with: " "))
            if piece.offset % 2 == 1 {
                run.font = Font.rickCaption.bold()
                run.foregroundColor = Color.rickTextPrimary
                matched = true
            }
            result += run
        }
        return matched ? result : AttributedString(snippet.replacing("\n", with: " "))
    }
}

/// An app's icon at row size, found once per app.
private struct AppIcon: View {
    let bundleID: String
    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable().scaledToFit() } else { Circle().fill(Color.timelineApp(bundleID)).padding(RickSpacing.xxs) }
        }
        .frame(width: RickSize.rowMark, height: RickSize.rowMark)
        .accessibilityHidden(true)
        .task(id: bundleID) {
            icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
    }
}
