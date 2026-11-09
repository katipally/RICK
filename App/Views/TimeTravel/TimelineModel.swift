import Observation
import RHome
import RTimeline
import RTools
import SwiftUI

/// One day of the timeline: its segments and a lightweight row per frame, the cursor on one of them, and that frame's picture.
/// Frames stream in page by page, so a huge day shows its first part at once. Nothing here is per frame in the view tree.
@MainActor @Observable
final class TimelineModel {
    /// What the preview holds for the selected frame.
    enum Picture: Equatable { case loading, ready, missing, unreadable }

    /// Rows read per query while a day streams in.
    private static let pageSize = 2_000
    /// Longest side, in pixels, the preview decodes. A full-resolution capture is several times larger than any panel shows.
    private static let previewEdge = 1_600
    private static let cacheLimit = 8
    /// The scrubber never zooms in past this many seconds, nor past the day's own length.
    static let shortestView: TimeInterval = 60

    private let store: TimelineStore
    let icons: TimelineIcons
    private let calendar = Calendar.current
    @ObservationIgnored var meetingRanges: (DateInterval) async -> [DateInterval]

    private(set) var day: Date
    private(set) var frames: [TimelineFrameRow] = []
    private(set) var segments: [TimelineSegmentRow] = []
    /// One per segment, same order, so drawing never hashes a name.
    private(set) var segmentColors: [Color] = []
    /// The segments folded into per-app and per-site stretches, for the scrubber's icon lane.
    private(set) var spans = TimelineSpans(segments: [])
    private(set) var meetings: [DateInterval] = []
    /// Running maximum of segment ends, so the first segment that reaches into a view is found by bisection.
    private(set) var segmentEndFloor: [TimeInterval] = []
    private(set) var isLoading = false
    private(set) var loadFailed = false
    /// The oldest to the newest frame kept, whichever day: the range the day picker allows.
    private(set) var available: DateInterval?
    /// What the day covers, trimmed to the day; nil while it has no data.
    private(set) var extent: DateInterval?
    /// What the scrubber shows: all of `extent` until the person zooms.
    private(set) var visible = DateInterval(start: .now, duration: TimelineModel.shortestView)
    private(set) var selected: Int?
    private(set) var detail: TimelineFrame?
    private(set) var image: CGImage?
    private(set) var picture = Picture.loading

    /// Where each segment id sits in `segments`.
    @ObservationIgnored private(set) var segmentIndex: [Int64: Int] = [:]
    @ObservationIgnored private var zoomed = false
    /// Where scrolling has taken the cursor between frames, so a slow scroll still gets there.
    @ObservationIgnored private var freeCursor: Date?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var cache = FrameCache(limit: TimelineModel.cacheLimit)

    init(store: TimelineStore, icons: TimelineIcons, meetingRanges: @escaping (DateInterval) async -> [DateInterval]) {
        self.store = store
        self.icons = icons
        self.meetingRanges = meetingRanges
        day = calendar.startOfDay(for: .now)
    }

    var isToday: Bool { calendar.isDateInToday(day) }
    var selectedRow: TimelineFrameRow? { selected.flatMap { frames.indices.contains($0) ? frames[$0] : nil } }
    var selectedSegment: TimelineSegmentRow? { selectedRow.flatMap { segmentIndex[$0.segmentID] }.map { segments[$0] } }
    /// The selected frame's full record, once it has loaded; it trails the cursor while the cursor moves.
    var loadedDetail: TimelineFrame? { detail.flatMap { $0.id == selectedRow?.id ? $0 : nil } }

    func color(ofSegment id: Int64) -> Color? { segmentIndex[id].map { segmentColors[$0] } }

    /// The segment at `time`, give or take `tolerance` seconds so a segment thinner than a pixel can still be hit. A captured segment beats a gap, and the later start
    /// beats an earlier one. O(log S + segments inside the longest one).
    func segment(at time: Date, tolerance: TimeInterval) -> TimelineSegmentRow? {
        let (early, late) = (time.addingTimeInterval(-tolerance), time.addingTimeInterval(tolerance))
        var (low, high) = (0, segmentEndFloor.count)
        while low < high {
            let middle = (low + high) / 2
            if segmentEndFloor[middle] < early.timeIntervalSinceReferenceDate { low = middle + 1 } else { high = middle }
        }
        var best: TimelineSegmentRow?
        for segment in segments[low...] {
            if segment.start > late { break }
            if segment.end < early || (segment.isGap && best?.isGap == false) { continue }
            best = segment
        }
        return best
    }

    // MARK: Days

    /// The days the picker allows: from the oldest frame's day to today.
    var days: ClosedRange<Date> {
        let today = calendar.startOfDay(for: .now)
        return min(available.map { calendar.startOfDay(for: $0.start) } ?? today, today)...today
    }

    func canStep(days delta: Int) -> Bool {
        calendar.date(byAdding: .day, value: delta, to: day).map(days.contains) ?? false
    }

    func step(days delta: Int) {
        if canStep(days: delta), let next = calendar.date(byAdding: .day, value: delta, to: day) { show(day: next) }
    }

    /// Loads `day` and puts the cursor on its newest frame, or on `focus` when given.
    func show(day: Date, focus: (id: Int64, time: Date)? = nil) {
        loadTask?.cancel()
        detailTask?.cancel()
        generation += 1
        let token = generation
        self.day = calendar.startOfDay(for: day)
        frames = []
        segments = []
        segmentColors = []
        spans = TimelineSpans(segments: [])
        segmentEndFloor = []
        segmentIndex = [:]
        meetings = []
        extent = nil
        zoomed = false
        loadFailed = false
        isLoading = true
        clearSelection()
        loadTask = Task { await load(token: token, focus: focus) }
    }

    /// Opens the day of a search hit and puts the cursor on its frame.
    func show(frame id: Int64, at time: Date) { show(day: time, focus: (id, time)) }

    /// Loads the day the first time the tab shows it.
    func start() { if generation == 0 { show(day: .now) } }

    private func load(token: Int, focus: (id: Int64, time: Date)?) async {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return }
        do {
            let found = try await store.segments(in: interval)
            guard token == generation else { return }
            setSegments(found)
            var after: TimelineFrameRow?
            while true {
                let page = try await store.frames(in: interval, after: after, limit: Self.pageSize)
                guard token == generation else { return }
                frames += page
                after = page.last
                updateExtent(in: interval)
                if page.count < Self.pageSize { break }
            }
            available = try? await store.span()
            let ranges = await meetingRanges(interval)
            guard token == generation else { return }
            meetings = ranges
            isLoading = false
            if let focus, let index = index(of: focus.id, at: focus.time) { select(index: index) } else if !frames.isEmpty { select(index: frames.count - 1) }
        } catch {
            guard token == generation else { return }
            loadFailed = true
            isLoading = false
        }
    }

    /// Brings in frames captured since the last read, for the day being today. A pass is one query when nothing is new.
    func refresh() async {
        guard !isLoading, isToday, let interval = calendar.dateInterval(of: .day, for: day) else { return }
        let token = generation
        var added = false
        while true {
            guard let page = try? await store.frames(in: interval, after: frames.last, limit: Self.pageSize), token == generation, !page.isEmpty else { break }
            frames += page
            added = true
            if page.count < Self.pageSize { break }
        }
        guard added, let found = try? await store.segments(in: interval), token == generation else { return }
        setSegments(found)
        updateExtent(in: interval)
        available = try? await store.span()
    }

    private func setSegments(_ found: [TimelineSegmentRow]) {
        segments = found
        segmentColors = found.map { $0.isGap ? .clear : .timelineApp($0.bundleID) }
        spans = TimelineSpans(segments: found)
        segmentIndex = Dictionary(found.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var floor = -Double.infinity
        segmentEndFloor = found.map { floor = max(floor, $0.end.timeIntervalSinceReferenceDate); return floor }
    }

    private func updateExtent(in interval: DateInterval) {
        let starts = [segments.first?.start, frames.first?.time].compactMap { $0 }
        let ends = [segmentEndFloor.last.map { Date(timeIntervalSinceReferenceDate: $0) }, frames.last?.time].compactMap { $0 }
        guard let first = starts.min(), let last = ends.max() else { return }
        let start = max(first, interval.start), end = min(max(last, start.addingTimeInterval(Self.shortestView)), interval.end)
        extent = DateInterval(start: start, end: max(end, start.addingTimeInterval(1)))
        if !zoomed, let extent { visible = extent }
    }

    // MARK: Cursor

    /// The index of the frame nearest `time`; nil with no frames. O(log F).
    func nearest(to time: Date) -> Int? {
        guard !frames.isEmpty else { return nil }
        let above = lowerBound(of: time)
        guard above > 0 else { return 0 }
        guard above < frames.count else { return frames.count - 1 }
        return time.timeIntervalSince(frames[above - 1].time) <= frames[above].time.timeIntervalSince(time) ? above - 1 : above
    }

    /// The first index whose frame is at or after `time`. O(log F).
    func lowerBound(of time: Date) -> Int {
        var (low, high) = (0, frames.count)
        while low < high {
            let middle = (low + high) / 2
            if frames[middle].time < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func index(of id: Int64, at time: Date) -> Int? {
        var index = lowerBound(of: time)
        while index < frames.count, frames[index].time == time {
            if frames[index].id == id { return index }
            index += 1
        }
        return nearest(to: time)
    }

    /// Puts the cursor at the point `fraction` of the way across the visible range.
    func scrub(toFraction fraction: Double) {
        let time = visible.start.addingTimeInterval(visible.duration * min(max(fraction, 0), 1))
        if let index = nearest(to: time) { select(index: index) }
    }

    /// Moves the cursor by `seconds`, remembering the exact spot so slow scrolling accumulates.
    func scrub(bySeconds seconds: TimeInterval) {
        guard let base = freeCursor ?? selectedRow?.time else { return }
        let target = base.addingTimeInterval(seconds)
        if let index = nearest(to: target) {
            select(index: index, snap: false)
            freeCursor = target
        }
    }

    func step(frames count: Int) {
        guard let selected else { return }
        select(index: min(max(selected + count, 0), frames.count - 1))
    }

    /// One minute on, or back, landing on a different frame when the minute holds none.
    func step(minutes: Int) {
        guard let selected, let index = nearest(to: frames[selected].time.addingTimeInterval(Double(minutes) * 60)) else { return }
        select(index: index == selected ? min(max(index + minutes.signum(), 0), frames.count - 1) : index)
    }

    // MARK: View window

    /// Narrows the visible range by `factor` (wider when below 1) around the point `anchor` of the way across it.
    func zoom(by factor: Double, around anchor: Double) {
        guard let extent, factor > 0 else { return }
        let anchor = min(max(anchor, 0), 1)
        let span = min(max(visible.duration / factor, min(Self.shortestView, extent.duration)), extent.duration)
        let pivot = visible.start.addingTimeInterval(visible.duration * anchor)
        zoomed = span < extent.duration
        visible = window(start: pivot.addingTimeInterval(-span * anchor), span: span, in: extent)
    }

    func pan(bySeconds seconds: TimeInterval) {
        guard zoomed, let extent else { return }
        visible = window(start: visible.start.addingTimeInterval(seconds), span: visible.duration, in: extent)
    }

    func showAll() {
        guard let extent else { return }
        zoomed = false
        visible = extent
    }

    private func window(start: Date, span: TimeInterval, in extent: DateInterval) -> DateInterval {
        let latest = extent.end.addingTimeInterval(-span)
        return DateInterval(start: min(max(start, extent.start), max(latest, extent.start)), duration: span)
    }

    /// Keeps the cursor on screen when a step or a jump took it out of a zoomed range.
    private func reveal(_ time: Date) {
        guard zoomed, !visible.contains(time) else { return }
        pan(bySeconds: time.timeIntervalSince(visible.start) - visible.duration / 2)
    }

    // MARK: Selection

    private func clearSelection() {
        selected = nil
        detail = nil
        image = nil
        picture = .loading
        freeCursor = nil
    }

    /// Selects a frame at once and loads its record and picture after 60 ms of stillness, so a drag does no decoding.
    func select(index: Int, snap: Bool = true) {
        guard frames.indices.contains(index) else { return }
        if snap { freeCursor = nil }
        guard index != selected || detail?.id != frames[index].id else { return }
        selected = index
        let row = frames[index]
        reveal(row.time)
        detailTask?.cancel()
        if let hit = cache.get(row.id) {
            show(hit.frame, hit.image)
            return
        }
        picture = .loading
        detailTask = Task { [store] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            guard let frame = try? await store.frame(id: row.id) else {
                if !Task.isCancelled { detail = nil; image = nil; picture = .missing }
                return
            }
            let decode = Task.detached(priority: .userInitiated) { await TimelineTool.cgImage(of: frame.image, maxEdge: Self.previewEdge) }
            let decoded = await withTaskCancellationHandler { await decode.value } onCancel: { decode.cancel() }
            guard !Task.isCancelled else { return }
            cache.put(frame, decoded)
            show(frame, decoded)
        }
    }

    private func show(_ frame: TimelineFrame, _ decoded: CGImage?) {
        detail = frame
        image = decoded
        picture = decoded != nil ? .ready : frame.image == .missing ? .missing : .unreadable
    }
}

/// A few recently shown frames, newest last, so stepping back and forth does not decode again. O(limit) per use.
private struct FrameCache {
    struct Entry {
        let frame: TimelineFrame
        let image: CGImage?
    }

    let limit: Int
    private var order: [Int64] = []
    private var entries: [Int64: Entry] = [:]

    init(limit: Int) { self.limit = limit }

    mutating func get(_ id: Int64) -> Entry? {
        guard let entry = entries[id] else { return nil }
        order.removeAll { $0 == id }
        order.append(id)
        return entry
    }

    mutating func put(_ frame: TimelineFrame, _ image: CGImage?) {
        order.removeAll { $0 == frame.id }
        order.append(frame.id)
        entries[frame.id] = Entry(frame: frame, image: image)
        while order.count > limit { entries[order.removeFirst()] = nil }
    }
}

extension Color {
    /// The same hue for the same app in every launch: a hash that does not change between runs, unlike `hashValue`.
    static func timelineApp(_ bundleID: String) -> Color {
        let hash = bundleID.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.55, brightness: 0.95)
    }
}
