import AppKit
import RTimeline
import SwiftUI

/// The day as one strip: a bar per frame in its app's color over a faint band for the segment, hatching where nothing was captured, ticks for the hours and a strip for meetings.
/// Under it a lane of spans, one per app (per site in a browser), each with its icon at the start and its name when it fits.
/// It is one `Canvas`, so a day of tens of thousands of frames costs a draw, never a view. Drag, scroll, pinch and the arrow keys move the cursor.
/// Hovering draws a hairline at the pointer. A right-click offers `commands` for the segment under the pointer, and VoiceOver offers them for the segment at the cursor.
struct TimelineScrubber: View {
    let model: TimelineModel
    let commands: (TimelineSegmentRow?) -> [ScrubberCommand]
    @FocusState private var focused: Bool
    @State private var width: CGFloat = 1
    @ScaledMetric(relativeTo: .footnote) private var tickBand: CGFloat = 18
    @State private var hover: CGFloat?
    @ScaledMetric(relativeTo: .body) private var laneHeight: CGFloat = 30
    @ScaledMetric(relativeTo: .body) private var spanHeight: CGFloat = 22
    @Environment(\.displayScale) private var displayScale

    private var height: CGFloat { tickBand + laneHeight + RickSpacing.xxs + spanHeight }

    var body: some View {
        let painter = ScrubberPainter(model: model, scale: displayScale, tickBand: tickBand, spanBand: spanHeight, hover: hover.map(time(atX:)))
        Canvas { context, size in painter.draw(&context, size) }
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hover = point.x
                case .ended: hover = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                focused = true
                hover = drag.location.x
                model.scrub(toFraction: drag.location.x / width)
            }.onEnded { drag in
                if !CGRect(x: 0, y: 0, width: width, height: height).contains(drag.location) { hover = nil }
            })
            .overlay {
                ScrubberInput(onScroll: scroll, onMagnify: { delta, fraction in model.zoom(by: 1 + delta, around: fraction) }, menu: { fraction in
                    let time = model.visible.start.addingTimeInterval(model.visible.duration * min(max(fraction, 0), 1))
                    return commands(model.segment(at: time, tolerance: model.visible.duration / width))
                })
            }
            .onGeometryChange(for: CGFloat.self, of: { max($0.size.width, 1) }) { width = $0 }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hover = nil }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hover = nil }
            .task(id: neededSites) { model.icons.want(neededSites) }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in
                let direction = press.key == .rightArrow ? 1 : press.key == .leftArrow ? -1 : 0
                guard direction != 0 else { return .ignored }
                if press.modifiers.contains(.shift) { model.step(minutes: direction) } else { model.step(frames: direction) }
                return .handled
            }
            .onAppear { focused = true }
            .accessibilityElement()
            .accessibilityLabel("Timeline")
            .accessibilityValue(model.selectedRow.map { Text($0.time, format: .dateTime.hour().minute().second()) } ?? Text("No frame"))
            .accessibilityAdjustableAction { direction in model.step(frames: direction == .increment ? 1 : -1) }
            .accessibilityActions { ForEach(commands(model.selectedSegment)) { command in Button(command.title, action: command.run) } }
    }

    private func time(atX x: CGFloat) -> Date {
        model.visible.start.addingTimeInterval(model.visible.duration * min(max(x / width, 0), 1))
    }

    /// The sites of the spans in view wide enough to show an icon: at most one screenful, so a huge day asks for what can be seen. O(spans in view).
    private var neededSites: [TimelineIcons.SiteRequest] {
        let minimum = spanHeight
        var seen = Set<String>()
        var found: [TimelineIcons.SiteRequest] = []
        for index in model.spans.visible(in: model.visible) {
            let span = model.spans.spans[index]
            guard span.end >= model.visible.start, span.end.timeIntervalSince(max(span.start, model.visible.start)) / model.visible.duration * width >= minimum,
                  let request = TimelineIcons.SiteRequest(span), seen.insert(request.host).inserted else { continue }
            found.append(request)
            if found.count == Self.siteLimit { break }
        }
        return found
    }

    private static let siteLimit = 64

    /// Sideways scroll moves the cursor by the time it sweeps; upward scroll zooms in; a notched wheel steps a frame.
    private func scroll(_ dx: CGFloat, _ dy: CGFloat, precise: Bool, fraction: Double) {
        guard precise else {
            if dy != 0 { model.step(frames: dy > 0 ? -1 : 1) }
            return
        }
        if abs(dx) >= abs(dy) {
            model.scrub(bySeconds: Double(dx) * model.visible.duration / Double(width))
        } else {
            model.zoom(by: exp(Double(dy) * 0.01), around: fraction)
        }
    }
}

/// Everything one draw reads, copied out of the model so the canvas redraws exactly when the data does.
private struct ScrubberPainter {
    let visible: DateInterval
    let day: Date
    let frames: [TimelineFrameRow]
    let segments: [TimelineSegmentRow]
    let colors: [Color]
    let endFloor: [TimeInterval]
    let meetings: [DateInterval]
    let cursor: Date?
    let segmentIndex: [Int64: Int]
    let scale: CGFloat
    let tickBand: CGFloat
    let spanBand: CGFloat
    let spans: TimelineSpans
    let appIcons: [String: NSImage]
    let siteIcons: [String: NSImage]
    let hover: Date?

    /// Tick spacings in seconds, tried in order until labels fit.
    private static let steps: [TimeInterval] = [60, 300, 900, 1_800, 3_600, 7_200, 10_800, 21_600, 43_200]

    @MainActor init(model: TimelineModel, scale: CGFloat, tickBand: CGFloat, spanBand: CGFloat, hover: Date?) {
        visible = model.visible
        day = model.day
        frames = model.frames
        segments = model.segments
        colors = model.segmentColors
        endFloor = model.segmentEndFloor
        meetings = model.meetings
        cursor = model.selectedRow?.time
        segmentIndex = model.segmentIndex
        self.scale = scale
        self.tickBand = tickBand
        self.spanBand = spanBand
        self.hover = hover
        spans = model.spans
        appIcons = Dictionary(uniqueKeysWithValues: spans.apps.map { ($0, model.icons.app($0)) })
        siteIcons = model.icons.sites
    }

    func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        let gap = RickSpacing.xxs
        guard size.width > 0, size.height > tickBand + spanBand + gap, visible.duration > 0 else { return }
        let lane = CGRect(x: 0, y: tickBand, width: size.width, height: size.height - tickBand - spanBand - gap)
        let lanePath = Path(roundedRect: lane, cornerRadius: RickRadius.chip)
        context.fill(lanePath, with: .color(.rickWell))
        var inner = context
        inner.clip(to: lanePath)
        paintSegments(&inner, lane)
        paintFrames(&inner, lane)
        paintMeetings(&inner, lane)
        paintSpans(&context, CGRect(x: 0, y: lane.maxY + gap, width: size.width, height: spanBand))
        paintTicks(&context, size, lane)
        paintHover(&context, size)
        paintCursor(&context, size)
    }

    private func x(_ time: Date, _ width: CGFloat) -> CGFloat { time.timeIntervalSince(visible.start) / visible.duration * width }

    /// The segments reaching into the view. Starts at the first whose running-maximum end gets there, and stops at the first that starts after it. O(log S + visible).
    private func visibleSegments() -> Range<Int> {
        var (low, high) = (0, endFloor.count)
        let from = visible.start.timeIntervalSinceReferenceDate
        while low < high {
            let middle = (low + high) / 2
            if endFloor[middle] < from { low = middle + 1 } else { high = middle }
        }
        var end = low
        while end < segments.count, segments[end].start < visible.end { end += 1 }
        return low..<end
    }

    private func paintSegments(_ context: inout GraphicsContext, _ lane: CGRect) {
        let hatchStep = RickSpacing.xxs
        for index in visibleSegments() where segments[index].end >= visible.start {
            let segment = segments[index]
            let left = max(x(segment.start, lane.width), 0), right = min(x(segment.end, lane.width), lane.width)
            let rect = CGRect(x: left, y: lane.minY, width: max(right - left, 1 / scale), height: lane.height)
            if segment.isGap {
                context.fill(Path(rect), with: .color(.rickTextTertiary.opacity(RickOpacity.wash)))
                var hatch = context
                hatch.clip(to: Path(rect))
                var lines = Path()
                var start = rect.minX - lane.height
                while start < rect.maxX {
                    lines.move(to: CGPoint(x: start, y: lane.maxY))
                    lines.addLine(to: CGPoint(x: start + lane.height, y: lane.minY))
                    start += hatchStep
                }
                hatch.stroke(lines, with: .color(.rickTextTertiary.opacity(RickOpacity.edge)), lineWidth: RickSize.hairline)
            } else {
                context.fill(Path(rect), with: .color(colors[index].opacity(RickOpacity.wash)))
            }
        }
    }

    /// A bar per frame while they fit; past one per pixel column, a bar per column in the color of the segment that fills most of it. O(F in view) or O(columns + segments in view).
    private func paintFrames(_ context: inout GraphicsContext, _ lane: CGRect) {
        let columns = max(1, Int(lane.width * scale)), column = 1 / scale
        let low = bound(visible.start), high = bound(visible.end)
        guard high > low else { return }
        guard high - low > columns else {
            for row in frames[low..<high] {
                let color = segmentIndex[row.segmentID].map { colors[$0] } ?? .rickAccent
                context.fill(Path(CGRect(x: x(row.time, lane.width) - column / 2, y: lane.minY, width: max(column, 1), height: lane.height)), with: .color(color))
            }
            return
        }
        var best = [Int](repeating: -1, count: columns), overlap = [TimeInterval](repeating: 0, count: columns)
        let seconds = visible.duration / Double(columns)
        for index in visibleSegments() where !segments[index].isGap && segments[index].end >= visible.start {
            let start = segments[index].start.timeIntervalSince(visible.start), end = segments[index].end.timeIntervalSince(visible.start)
            let first = max(Int(start / seconds), 0), last = min(Int(end / seconds), columns - 1)
            guard first <= last else { continue }
            for c in first...last {
                let shared = min(end, Double(c + 1) * seconds) - max(start, Double(c) * seconds)
                if shared > overlap[c] { overlap[c] = shared; best[c] = index }
            }
        }
        var c = 0
        while c < columns {
            guard best[c] >= 0 else { c += 1; continue }
            var end = c + 1
            while end < columns, best[end] == best[c] { end += 1 }
            context.fill(Path(CGRect(x: lane.width * Double(c) / Double(columns), y: lane.minY, width: lane.width * Double(end - c) / Double(columns), height: lane.height)), with: .color(colors[best[c]]))
            c = end
        }
    }

    private func bound(_ time: Date) -> Int {
        var (low, high) = (0, frames.count)
        while low < high {
            let middle = (low + high) / 2
            if frames[middle].time < time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// A colored span per app or site, its icon at its start (held at the left edge while the start is scrolled out), and its name after it when the whole name fits.
    private func paintSpans(_ context: inout GraphicsContext, _ band: CGRect) {
        let bandPath = Path(roundedRect: band, cornerRadius: RickRadius.chip)
        context.fill(bandPath, with: .color(.rickWell))
        var inner = context
        inner.clip(to: bandPath)
        let padding = RickSpacing.hair, icon = band.height - 2 * padding
        for index in spans.visible(in: visible) where spans.spans[index].end >= visible.start {
            let span = spans.spans[index]
            let left = max(x(span.start, band.width), 0), right = min(x(span.end, band.width), band.width)
            let rect = CGRect(x: left, y: band.minY, width: max(right - left, 1 / scale), height: band.height)
            let color = Color.timelineApp(span.bundleID)
            inner.fill(Path(rect.insetBy(dx: 1 / (2 * scale), dy: 0)), with: .color(color.opacity(RickOpacity.tint)))
            guard rect.width >= icon + 2 * padding else { continue }
            let frame = CGRect(x: rect.minX + padding, y: band.minY + padding, width: icon, height: icon)
            var picture = inner
            picture.clip(to: Path(roundedRect: frame, cornerRadius: icon / 5))
            let image = span.host.flatMap { siteIcons[$0] } ?? appIcons[span.bundleID]
            if let image { picture.draw(picture.resolve(Image(nsImage: image)), in: frame) }
            let label = inner.resolve(Text(span.host ?? span.appName).font(.rickFootnote).foregroundStyle(Color.rickTextPrimary))
            let room = rect.maxX - frame.maxX - 3 * padding
            if label.measure(in: CGSize(width: .infinity, height: band.height)).width <= room {
                inner.draw(label, at: CGPoint(x: frame.maxX + 2 * padding, y: band.midY), anchor: .leading)
            }
        }
    }

    private func paintHover(_ context: inout GraphicsContext, _ size: CGSize) {
        guard let hover, visible.contains(hover) || hover == visible.end else { return }
        context.fill(Path(CGRect(x: x(hover, size.width) - RickSize.hairline / 2, y: tickBand, width: RickSize.hairline, height: size.height - tickBand)), with: .color(.rickTextSecondary.opacity(RickOpacity.dimmed)))
    }

    private func paintMeetings(_ context: inout GraphicsContext, _ lane: CGRect) {
        for meeting in meetings where meeting.end >= visible.start && meeting.start <= visible.end {
            let left = max(x(meeting.start, lane.width), 0), right = min(x(meeting.end, lane.width), lane.width)
            context.fill(Path(CGRect(x: left, y: lane.minY, width: max(right - left, 1), height: RickSpacing.xxs)), with: .color(.rickAccent))
        }
    }

    private func paintTicks(_ context: inout GraphicsContext, _ size: CGSize, _ lane: CGRect) {
        let sample = context.resolve(Text("00:00 PM").font(.rickFootnote))
        let labelWidth = sample.measure(in: size).width
        guard let step = Self.steps.first(where: { $0 * size.width / visible.duration >= labelWidth * 1.5 }) ?? Self.steps.last else { return }
        let origin = day.timeIntervalSinceReferenceDate
        var tick = origin + (((visible.start.timeIntervalSinceReferenceDate - origin) / step).rounded(.up) * step)
        var lines = Path()
        while tick <= visible.end.timeIntervalSinceReferenceDate {
            let time = Date(timeIntervalSinceReferenceDate: tick)
            let position = x(time, size.width)
            lines.move(to: CGPoint(x: position, y: lane.minY - RickSpacing.xxs))
            lines.addLine(to: CGPoint(x: position, y: lane.minY))
            let label = context.resolve(Text(time, format: .dateTime.hour().minute()).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary))
            let half = label.measure(in: size).width / 2
            context.draw(label, at: CGPoint(x: min(max(position, half), size.width - half), y: (lane.minY - RickSpacing.xxs) / 2), anchor: .center)
            tick += step
        }
        context.stroke(lines, with: .color(.rickTextTertiary), lineWidth: RickSize.hairline)
    }

    private func paintCursor(_ context: inout GraphicsContext, _ size: CGSize) {
        guard let cursor, visible.contains(cursor) || cursor == visible.end else { return }
        let position = x(cursor, size.width)
        context.fill(Path(CGRect(x: position - RickSize.hairline, y: 0, width: 2 * RickSize.hairline, height: size.height)), with: .color(.rickTextPrimary))
        context.fill(Path(ellipseIn: CGRect(x: position - RickSpacing.xxs, y: 0, width: 2 * RickSpacing.xxs, height: 2 * RickSpacing.xxs)), with: .color(.rickAccent))
    }
}

/// Catches scroll-wheel and pinch events over the scrubber. It answers hit tests for those events only, so clicks and drags still reach SwiftUI.
private struct ScrubberInput: NSViewRepresentable {
    var onScroll: (CGFloat, CGFloat, _ precise: Bool, _ fraction: Double) -> Void
    var onMagnify: (Double, _ fraction: Double) -> Void
    /// The commands for the point `fraction` of the way across; none means no menu.
    var menu: (_ fraction: Double) -> [ScrubberCommand]

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.onScroll = onScroll
        view.onMagnify = onMagnify
        view.commands = menu
    }

    final class InputView: NSView {
        var onScroll: ((CGFloat, CGFloat, Bool, Double) -> Void)?
        var onMagnify: ((Double, Double) -> Void)?
        var commands: ((Double) -> [ScrubberCommand])?

        override func hitTest(_ point: NSPoint) -> NSView? {
            let event = NSApp.currentEvent
            switch event?.type {
            case .scrollWheel, .magnify, .rightMouseDown: return super.hitTest(point)
            case .leftMouseDown where event?.modifierFlags.contains(.control) == true: return super.hitTest(point)
            default: return nil
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let found = commands?(fraction(of: event)) ?? []
            guard !found.isEmpty else { return nil }
            let menu = NSMenu()
            var previous: Bool?
            for command in found {
                if command.destructive, previous == false { menu.addItem(.separator()) }
                previous = command.destructive
                let item = NSMenuItem(title: command.title, action: #selector(MenuAction.fire), keyEquivalent: "")
                let action = MenuAction(command.run)
                item.target = action
                item.representedObject = action
                item.image = command.image ?? NSImage(systemSymbolName: command.symbol, accessibilityDescription: nil)
                menu.addItem(item)
            }
            return menu
        }

        private func fraction(of event: NSEvent) -> Double {
            bounds.width > 0 ? Double(convert(event.locationInWindow, from: nil).x / bounds.width) : 0.5
        }

        override func scrollWheel(with event: NSEvent) {
            onScroll?(event.scrollingDeltaX, event.scrollingDeltaY, event.hasPreciseScrollingDeltas, fraction(of: event))
        }

        override func magnify(with event: NSEvent) { onMagnify?(Double(event.magnification), fraction(of: event)) }
    }

    /// Runs a command for a menu item, which holds it as its represented object because a menu item's target is not retained.
    @MainActor private final class MenuAction: NSObject {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        @objc func fire() { run() }
    }
}
