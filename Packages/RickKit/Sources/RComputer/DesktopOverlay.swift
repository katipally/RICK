import AppKit
import QuartzCore
import RCore
import RHome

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

/// Rick's agent cursor, a click-through panel, one per process. Rick drives the user's own pointer, so the arrow is hidden: this draws a halo and a label at the pointer, or at the
/// element for an action done through accessibility, saying what Rick is doing (`show(_:at:)`). What else the person needs to know while Rick works in an app (which app,
/// whose input, how to stop) goes to `ComputerUseStatus`, which the notch pill shows.
@MainActor
final class DesktopOverlay: NSObject {
    private static var process: DesktopOverlay?

    /// The overlay of this process, made on first use. Each turn reports to its own `status`.
    static func shared(status: ComputerUseStatus) -> DesktopOverlay {
        let overlay = process ?? DesktopOverlay(status: status)
        overlay.status = status
        process = overlay
        return overlay
    }

    /// Just above the normal windows, for when the cursor cannot sit directly above its target.
    private static let floatingLevel = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1)

    private let cursor: NSPanel
    private let cursorView = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.surface.size))
    private var status: ComputerUseStatus
    private let pointer: @MainActor () -> CGPoint
    private var visible = false
    private var finished = false
    private var lastPoint: CGPoint?
    private var screenWatcher: NSObjectProtocol?
    private var appWatcher: NSObjectProtocol?
    private var screenFrames = NSScreen.screens.map(\.frame)
    private var effects = CursorEffects.policy(reduceMotion: false)
    private var stacking = CursorStacking.floating
    private var idle: Task<Void, Never>?
    private var chip: CursorChip?
    private var chipExpiry: Task<Void, Never>?
    private var dimmed = false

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
        // Visible to the user's own recordings and shares. Rick's screenshots still never show it: window captures are of one window, and display captures
        // leave out every window of this process (`SensitiveApps.hiddenPIDs`).
        cursor.sharingType = .readOnly
        cursor.isOpaque = false
        cursor.backgroundColor = .clear
        cursor.ignoresMouseEvents = true
        cursor.hasShadow = false
        cursor.contentView = cursorView
        cursorView.setAccessibilityElement(false)
    }

    func show(app: String) {
        finished = false
        status.start(app: app)
        if !visible {
            visible = true
            ComputerTrace.log("agent cursor shown for \(app)")
            screenWatcher = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            }
            // The person switching apps changes what is in front of the target, so the cursor's place in the stack is decided again.
            appWatcher = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStacking() }
            }
        }
    }

    /// Marks `action` at `point`, or where the cursor was last shown, or at the real pointer when it has not been: the halo and label for a gesture and for an accessibility act alike.
    /// Typing and a drag call this again as they go, which keeps their label up for as long as they last.
    func show(_ action: CursorAction, at point: CGPoint? = nil) {
        guard !finished else { return }
        wake()
        cursorView.setArrowHidden(true)
        cursorView.setFloating(false)
        stacking = .floating
        restack()
        let spot = point ?? lastPoint ?? pointer()
        lastPoint = spot
        placeCursor(spot)
        switch action {
        case .click: cursorView.click(effects); mark(.rick)
        case .typing: mark(.typing)
        case .keys(let label): mark(.keys(label))
        case .scroll(let direction): cursorView.showScroll(direction, effects: effects)
        case .drag: mark(.keys(String(localized: "Drag", bundle: .module, comment: "Label beside Rick's cursor while it drags")))
        case .menu: mark(.keys(String(localized: "Menu", bundle: .module, comment: "Label beside Rick's cursor while it chooses a menu item")))
        case .window: mark(.keys(String(localized: "Window", bundle: .module, comment: "Label beside Rick's cursor while it moves or resizes a window")))
        case .value: mark(.keys(String(localized: "Edit", bundle: .module, comment: "Label beside Rick's cursor while it sets a field's value")))
        case .hover: mark(.rick)
        }
        settle()
    }

    /// Shows `chip` beside the cursor for about a second, or longer when it is shown again.
    private func mark(_ chip: CursorChip) {
        self.chip = chip
        cursorView.setChip(chip, effects: effects)
        chipExpiry?.cancel()
        chipExpiry = Task { [weak self] in
            try? await Task.sleep(for: CursorLook.cue)
            guard let self, !Task.isCancelled else { return }
            self.chip = nil
            cursorView.setChip(nil, effects: effects)
        }
    }

    private func placeCursor(_ point: CGPoint) {
        // The exact arrow tip is on the action's point; the rest of the window never changes where an action lands or intercepts a click.
        guard let origin = OverlayGeometry.windowOrigin(forTip: point, tipInWindow: AgentCursorView.surface.tip, screens: screenFrames) else { return }
        cursor.setFrameOrigin(origin)
        if !cursor.isVisible { restack() }
    }

    private func refreshScreens() { screenFrames = NSScreen.screens.map(\.frame) }

    private func updateStacking() {
        stacking = .floating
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

    /// Back from idle: reads the motion setting afresh, shows the cursor again if it faded and keeps it from fading while there is work.
    private func wake() {
        effects = .policy(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        idle?.cancel()
        idle = nil
        cursorView.setArrowHidden(false)
        guard dimmed else { return }
        dimmed = false
        ComputerTrace.log("agent cursor shown")
        cursorView.restyle()
        cursorView.setShown(true, duration: effects.fadeIn)
        if lastPoint != nil { restack() }
    }

    private func settle() {
        idle?.cancel()
        guard !finished else { return }
        idle = Task { [weak self] in
            try? await Task.sleep(for: CursorLook.idleDelay)
            guard let self, !Task.isCancelled else { return }
            dimmed = true
            ComputerTrace.log("agent cursor hidden after \(CursorLook.idleDelay) idle")
            cursorView.setFloating(false)
            cursorView.setShown(false, duration: effects.fadeOut)
            try? await Task.sleep(for: .seconds(effects.fadeOut))
            if !Task.isCancelled { cursor.orderOut(nil) }
        }
    }

    private func screensChanged() {
        guard visible else { return }
        refreshScreens()
        if let lastPoint { placeCursor(lastPoint) }
        restack()
    }

    func hide() {
        if visible { ComputerTrace.log("agent cursor hidden at turn end") }
        finished = true
        idle?.cancel()
        idle = nil
        chipExpiry?.cancel()
        chipExpiry = nil
        chip = nil
        if let screenWatcher { NotificationCenter.default.removeObserver(screenWatcher) }
        screenWatcher = nil
        if let appWatcher { NSWorkspace.shared.notificationCenter.removeObserver(appWatcher) }
        appWatcher = nil
        lastPoint = nil
        dimmed = false
        cursorView.setShown(true, duration: 0)
        cursorView.setChip(nil, effects: effects)
        cursorView.setArrowHidden(false)
        cursor.orderOut(nil)
        status.end()
        visible = false
    }
}
