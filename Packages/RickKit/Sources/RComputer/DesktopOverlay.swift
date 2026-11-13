import AppKit
import QuartzCore
import RCore

/// Screen math for the cursor. Quartz points have a top-left origin on the primary display;
/// AppKit's have a bottom-left origin. Other displays can sit at negative coordinates in both.
enum OverlayGeometry {
    static func cocoaPoint(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: primaryHeight - point.y) }

    /// Where the cursor window goes so its tip lands on the Quartz point `tip`, kept on a display. AppKit's global space is anchored at the primary
    /// display's bottom-left whatever the other displays' heights, so one flip serves them all. Nil when there are no displays.
    static func windowOrigin(forTip tip: CGPoint, tipInWindow: CGPoint, screens: [CGRect]) -> CGPoint? {
        guard let primary = screens.first else { return nil }
        let target = clamped(cocoaPoint(tip, primaryHeight: primary.height), to: screens)
        return CGPoint(x: target.x - tipInWindow.x, y: target.y - tipInWindow.y)
    }

    /// The point itself when a display holds it, otherwise the nearest point on the nearest display.
    static func clamped(_ point: CGPoint, to screens: [CGRect]) -> CGPoint {
        guard !screens.contains(where: { $0.contains(point) }) else { return point }
        func nearest(_ rect: CGRect) -> CGPoint {
            CGPoint(x: min(max(point.x, rect.minX), rect.maxX - 1), y: min(max(point.y, rect.minY), rect.maxY - 1))
        }
        return screens.map(nearest).min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }
}

/// The overlay's look, as AppKit values. The app's Theme.swift cannot be imported here, so the few roles the overlay needs are mirrored
/// in this one place: change them together with the Rick tokens they name.
enum OverlayLook {
    /// The cursor's name badge is dark in both appearances, like the notch it belongs to, because it sits over any app.
    static let badge = NSColor(white: 0.09, alpha: 0.94)
    static let badgeText = NSColor(white: 1, alpha: 0.92)
    static let badgeRim = NSColor(white: 1, alpha: 0.22)
    /// How much of the badge the resting mark spans.
    static let badgeMarkShare: CGFloat = 0.8
    static let cursorOutline = NSColor(white: 1, alpha: 0.96)
    static let cursorShadow = NSColor(white: 0, alpha: 0.38)
    static let haloRest: CGFloat = 0.06, haloPressed: CGFloat = 0.20
}

/// Rick's agent cursor, a click-through panel. It identifies Rick's actions and, in the background, is the only thing that moves. While Rick uses the real pointer
/// the arrow is hidden and only the chip rides beside the user's own pointer. What else the
/// person needs to know while Rick works in an app (which app, whose input, how to stop) goes to `ComputerUseStatus`, which the notch pill shows.
@MainActor
final class DesktopOverlay: NSObject {
    /// Just above the normal windows, for when the cursor cannot sit directly above its target.
    private static let floatingLevel = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1)
    /// How often the cursor re-asserts its place in the stack while it moves, and re-reads the displays.
    private static let restackInterval: TimeInterval = 0.1, refitInterval: TimeInterval = 0.5

    private let cursor: NSPanel
    private let cursorView = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.surface.size))
    private let player = MotionPlayer(clock: { CACurrentMediaTime() })
    private let status: ComputerUseStatus
    private let pointer: @MainActor () -> CGPoint
    private var link: CADisplayLink?
    private var visible = false
    private var finished = false
    private var lastPoint: CGPoint?
    private var screenWatcher: NSObjectProtocol?
    private var appWatcher: NSObjectProtocol?
    private var screenFrames = NSScreen.screens.map(\.frame)
    private var effects = CursorEffects.policy(reduceMotion: false)
    private var stacking = CursorStacking.floating
    private var target: Int?
    private var activities: Set<CursorActivity> = []
    private var history: [(t: TimeInterval, point: CGPoint)] = []
    private var idle: Task<Void, Never>?
    private var dimmed = false
    private var lastRestack = 0.0, lastRefit = 0.0

    init(status: ComputerUseStatus, pointer: @escaping @MainActor () -> CGPoint = { CGEvent(source: nil)?.location ?? .zero }) {
        self.status = status
        self.pointer = pointer
        cursor = NSPanel(contentRect: NSRect(origin: .zero, size: AgentCursorView.surface.size),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        cursor.level = Self.floatingLevel
        cursor.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        cursor.isReleasedWhenClosed = false
        cursor.hidesOnDeactivate = false
        // Rick's own screenshots must never show the cursor: window captures are of one window and display captures drop Rick's own windows.
        cursor.sharingType = .none
        cursor.isOpaque = false
        cursor.backgroundColor = .clear
        cursor.ignoresMouseEvents = true
        cursor.hasShadow = false
        cursor.contentView = cursorView
        cursorView.setAccessibilityElement(false)
    }

    func waitingForIdle(_ on: Bool) { status.waiting(on) }

    func show(app: String) {
        finished = false
        status.start(app: app)
        refreshStatus()
        if !visible {
            visible = true
            screenWatcher = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            }
            // The person switching apps changes what is in front of the target, so the cursor's place in the stack is decided again.
            appWatcher = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStacking() }
            }
        }
    }

    /// Puts the cursor at `point` at once. Where it sits in the stack is whatever the last motion decided.
    func move(to point: CGPoint) {
        guard !finished else { return }
        wake()
        cursorView.setFloating(false)
        lastPoint = point
        placeCursor(point)
        settle()
    }

    /// Plays `plan` by the clock, one frame per display refresh, and returns when the cursor is on its end or the task is cancelled.
    /// `window` is the window being acted on: the cursor stacks directly above it. With no window, or while Rick uses the real pointer, it stacks above every normal window.
    func follow(_ plan: MotionPlan, window: Int?) async {
        guard !finished else { return }
        wake()
        cursorView.setFloating(false)
        refreshScreens()
        target = window
        updateStacking()
        history.removeAll()
        placeCursor(plan.start)
        startLink()
        await player.play(plan) { [weak self] point, now in self?.show(point, at: now) }
        guard !finished else { return }
        if !Task.isCancelled { show(plan.end, at: CACurrentMediaTime()); updateStacking() }
        cursorView.setFloating(effects.float)
        settle()
    }

    func begin(_ activity: CursorActivity) {
        guard !finished else { return }
        wake()
        activities.insert(activity)
        activitiesChanged(activity)
    }

    func end(_ activity: CursorActivity) {
        activities.remove(activity)
        activitiesChanged(activity)
        settle()
    }

    private func activitiesChanged(_ activity: CursorActivity) {
        cursorView.setChip(CursorChip.shown(realInput: activities.contains(.realInput), typing: activities.contains(.typing)), effects: effects)
        guard activity == .realInput else { return }
        if activities.contains(.realInput) {
            cursorView.setArrowHidden(true)
            placeCursor(pointer())
            startLink()
        }
        updateStacking()
        refreshStatus()
    }

    private func show(_ point: CGPoint, at now: TimeInterval) {
        if now - lastRefit > Self.refitInterval { refreshScreens(); lastRefit = now }
        lastPoint = point
        placeCursor(point)
        if now - lastRestack > Self.restackInterval { updateStacking(); lastRestack = now }
        guard effects.trail else { return }
        if let fresh = history.firstIndex(where: { now - $0.t <= MotionTail.span }) { history.removeFirst(fresh) }
        history.append((now, point))
        cursorView.setTail(MotionTail.offsets(history, now: now))
    }

    private func placeCursor(_ point: CGPoint) {
        // The exact arrow tip is on the action's point; the rest of the window never changes where an action lands or intercepts a click.
        guard let origin = OverlayGeometry.windowOrigin(forTip: point, tipInWindow: AgentCursorView.surface.tip, screens: screenFrames) else { return }
        cursor.setFrameOrigin(origin)
        if !cursor.isVisible { restack() }
    }

    private func refreshScreens() { screenFrames = NSScreen.screens.map(\.frame) }

    private func updateStacking() {
        let real = activities.contains(.realInput)
        var windows: [StackEntry] = []
        if !real, target != nil {
            let own = ProcessInfo.processInfo.processIdentifier
            windows = WindowCatalog.all(onScreenOnly: true).sorted { $0.zIndex > $1.zIndex }
                .filter { $0.windowID != cursor.windowNumber && $0.pid != own && $0.alpha > 0 }
                .map { StackEntry(id: $0.windowID, layer: $0.layer, bounds: $0.bounds) }
        }
        stacking = .decide(realPointer: real, target: target, windows: windows, point: lastPoint)
        restack()
    }

    private func restack() {
        cursor.alphaValue = stacking == .hidden ? 0 : 1
        switch stacking {
        case .hidden:
            break
        case .floating:
            cursor.level = Self.floatingLevel
            cursor.orderFrontRegardless()
        case .above(let window, let level, let raise):
            cursor.level = NSWindow.Level(rawValue: level)
            if raise { cursor.orderFrontRegardless() } else { cursor.order(.above, relativeTo: window) }
        }
    }

    private func startLink() {
        if link == nil {
            let created = cursorView.displayLink(target: self, selector: #selector(frame(_:)))
            created.add(to: .main, forMode: .common)
            link = created
        }
        link?.isPaused = false
    }

    @objc private func frame(_ link: CADisplayLink) {
        if activities.contains(.realInput) {
            let here = pointer()
            lastPoint = here
            placeCursor(here)
            return
        }
        let now = link.targetTimestamp
        player.tick(now)
        guard !player.isPlaying else { return }
        if let last = history.last, now - last.t < MotionTail.span {
            cursorView.setTail(MotionTail.offsets(history, now: now))
        } else {
            cursorView.setTail([])
            history.removeAll()
            link.isPaused = true
        }
    }

    /// Back from idle: reads the motion setting afresh, shows the cursor again if it faded and keeps it from fading while there is work.
    private func wake() {
        effects = .policy(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        idle?.cancel()
        idle = nil
        if !activities.contains(.realInput) { cursorView.setArrowHidden(false) }
        guard dimmed else { return }
        dimmed = false
        cursorView.restyle()
        cursorView.setShown(true, duration: effects.fadeIn)
        if lastPoint != nil { restack() }
    }

    private func settle() {
        idle?.cancel()
        guard activities.isEmpty, !finished else { return }
        idle = Task { [weak self] in
            try? await Task.sleep(for: CursorLook.idleDelay)
            guard let self, !Task.isCancelled else { return }
            dimmed = true
            cursorView.setFloating(false)
            cursorView.setShown(false, duration: effects.fadeOut)
            try? await Task.sleep(for: .seconds(effects.fadeOut))
            if !Task.isCancelled { cursor.orderOut(nil) }
        }
    }

    private func refreshStatus() {
        status.input(real: activities.contains(.realInput), keyboard: ComputerPermissions.inputMonitoring)
    }

    private func screensChanged() {
        guard visible else { return }
        refreshScreens()
        if let lastPoint { placeCursor(lastPoint) }
        restack()
    }

    func pulse() {
        guard !finished else { return }
        wake()
        cursorView.setFloating(false)
        cursorView.click(effects)
        settle()
    }

    func hide() {
        finished = true
        player.stop()
        link?.invalidate()
        link = nil
        idle?.cancel()
        idle = nil
        if let screenWatcher { NotificationCenter.default.removeObserver(screenWatcher) }
        screenWatcher = nil
        if let appWatcher { NSWorkspace.shared.notificationCenter.removeObserver(appWatcher) }
        appWatcher = nil
        lastPoint = nil
        target = nil
        activities.removeAll()
        history.removeAll()
        dimmed = false
        cursorView.setShown(true, duration: 0)
        cursorView.setChip(nil, effects: effects)
        cursorView.setTail([])
        cursorView.setArrowHidden(false)
        cursor.orderOut(nil)
        status.end()
        visible = false
    }
}

@MainActor
final class RickCursorView: NSView {
    static let size = NSSize(width: 104, height: 80)
    static let tip = NSPoint(x: 23, y: 61)
    var clicked = false
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        let halo = NSBezierPath(ovalIn: NSRect(x: 4, y: 29, width: 40, height: 40))
        NSColor.controlAccentColor.withAlphaComponent(clicked ? OverlayLook.haloPressed : OverlayLook.haloRest).setFill()
        halo.fill()
        if clicked {
            NSColor.controlAccentColor.highlight(withLevel: 0.3)?.withAlphaComponent(0.7).setStroke()
            halo.lineWidth = 1.5; halo.stroke()
        }
        let shadow = NSShadow()
        shadow.shadowColor = OverlayLook.cursorShadow
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()
        let arrow = NSBezierPath()
        arrow.move(to: Self.tip)
        arrow.line(to: NSPoint(x: 25, y: 31))
        arrow.curve(to: NSPoint(x: 27, y: 30), controlPoint1: NSPoint(x: 25, y: 29), controlPoint2: NSPoint(x: 26, y: 29))
        arrow.line(to: NSPoint(x: 33, y: 37))
        arrow.line(to: NSPoint(x: 39, y: 25))
        arrow.curve(to: NSPoint(x: 42, y: 24), controlPoint1: NSPoint(x: 40, y: 23), controlPoint2: NSPoint(x: 41, y: 23))
        arrow.line(to: NSPoint(x: 45, y: 26))
        arrow.curve(to: NSPoint(x: 46, y: 29), controlPoint1: NSPoint(x: 47, y: 27), controlPoint2: NSPoint(x: 47, y: 28))
        arrow.line(to: NSPoint(x: 39, y: 41))
        arrow.line(to: NSPoint(x: 49, y: 42))
        arrow.curve(to: NSPoint(x: 50, y: 45), controlPoint1: NSPoint(x: 51, y: 42), controlPoint2: NSPoint(x: 51, y: 44))
        arrow.close()
        NSGradient(starting: .controlAccentColor,
                   ending: NSColor.controlAccentColor.blended(withFraction: 0.35, of: .black) ?? .controlAccentColor)?.draw(in: arrow, angle: -90)
        OverlayLook.cursorOutline.setStroke()
        arrow.lineWidth = 1.5
        arrow.lineJoinStyle = .round
        arrow.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let badgeRect = NSRect(x: 49, y: 8, width: 23, height: 23)
        let badge = NSBezierPath(ovalIn: badgeRect)
        OverlayLook.badge.setFill(); badge.fill()
        OverlayLook.badgeRim.setStroke(); badge.lineWidth = 0.7; badge.stroke()
        OverlayLook.badgeText.setFill()
        let unit = OverlayLook.badgeMarkShare * min(badgeRect.width, badgeRect.height) / MarkGeometry.restSpan
        for dot in MarkGeometry.dots {
            var place = CGAffineTransform(translationX: badgeRect.midX, y: badgeRect.midY).scaledBy(x: unit, y: -unit)
                .translatedBy(x: dot.x - MarkGeometry.side / 2, y: dot.y - MarkGeometry.side / 2).scaledBy(x: dot.radius, y: dot.radius)
            if let placed = MarkGeometry.outline(variant: dot.variant).copy(using: &place) { NSBezierPath(cgPath: placed).fill() }
        }
    }
}
