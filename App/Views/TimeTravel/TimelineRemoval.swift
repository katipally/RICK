import AppKit
import RTimeline
import SwiftUI

/// What the person asked the timeline to forget, held until they confirm.
enum TimelineRemoval: Equatable {
    case segment(TimelineSegmentRow)
    case range(DateInterval)
}

/// An action on a stretch of the timeline. The scrubber offers the same list in its context menu, in VoiceOver's actions and in the day bar's menu.
struct ScrubberCommand: Identifiable {
    var title: String
    var symbol: String
    var destructive = false
    /// Replaces the symbol, for a command whose subject is an app.
    var image: NSImage?
    var run: @MainActor () -> Void
    var id: String { title }
}

/// Chooses the span to delete: the last quarter hour, the last hour, today so far, or any two moments.
struct TimelineRangePicker: View {
    private enum Choice: CaseIterable, Identifiable {
        case lastQuarter, lastHour, today, custom
        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .lastQuarter: "Last 15 minutes"
            case .lastHour: "Last hour"
            case .today: "Today"
            case .custom: "Custom range"
            }
        }
    }

    var onChoose: (DateInterval) -> Void
    @State private var choice = Choice.lastQuarter
    @State private var from = Date.now.addingTimeInterval(-3_600)
    @State private var to = Date.now

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            Text("Delete range").font(.rickRow)
            Picker("Range", selection: $choice) { ForEach(Choice.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            if choice == .custom {
                DatePicker("From", selection: $from, displayedComponents: [.date, .hourAndMinute])
                DatePicker("To", selection: $to, displayedComponents: [.date, .hourAndMinute])
            }
            HStack {
                Spacer(minLength: 0)
                Button("Delete…") { if let interval { onChoose(interval) } }
                    .buttonStyle(.rick(.destructive, size: .compact))
                    .disabled(interval == nil)
            }
        }
        .padding(RickSpacing.md)
        .frame(minWidth: 260)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The span chosen, read when asked so "last hour" means the hour before the click, not before the popover opened. Nil when a custom span is empty or backwards.
    private var interval: DateInterval? {
        let now = Date.now
        switch choice {
        case .lastQuarter: return DateInterval(start: now.addingTimeInterval(-900), end: now)
        case .lastHour: return DateInterval(start: now.addingTimeInterval(-3_600), end: now)
        case .today: return DateInterval(start: Calendar.current.startOfDay(for: now), end: now)
        case .custom: return from < to ? DateInterval(start: from, end: to) : nil
        }
    }
}

extension TimeTravelTabView {
    func searchApp(_ segment: TimelineSegmentRow) {
        ui.search?.app = TimelineApp(bundleID: segment.bundleID, name: segment.appName)
        ui.section = .search
    }

    func exclude(_ segment: TimelineSegmentRow) throws { try core.excludeFromTimeline(segment.bundleID) }

    func remove(_ removal: TimelineRemoval) async throws {
        guard let service = core.timelineService else { return }
        let span: DateInterval
        switch removal {
        case .segment(let segment): try await service.deleteSegment(segment.id); span = DateInterval(start: segment.start, end: max(segment.end, segment.start))
        case .range(let interval): try await service.delete(in: interval); span = interval
        }
        // A deletion drops the digest of every hour it touches, so the suggestions read from those hours go with it.
        let (from, to) = ((span.start.timeIntervalSince1970 / 3_600).rounded(.down) * 3_600, (span.end.timeIntervalSince1970 / 3_600).rounded(.up) * 3_600)
        core.screenMemory.purge { (from..<max(to, from + 3_600)).contains($0.time.timeIntervalSince1970) }
    }
}
