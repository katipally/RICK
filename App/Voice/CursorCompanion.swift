import AppKit
import QuartzCore

/// What the companion beside the pointer shows while a spoken exchange runs. Nil means hidden.
enum CompanionState: Equatable, CaseIterable {
    case listening, thinking, speaking

    /// A spoken turn only: typing a question or an announcement read aloud never summons it. Hearing wins over everything, then speech over the wait for it.
    static func resolve(voiceReady: Bool, voice: VoiceController.Phase, responding: Bool, spokenTurn: Bool, speaking: Bool) -> CompanionState? {
        guard voiceReady else { return nil }
        switch voice {
        case .preparing, .listening, .finishing: return .listening
        case .idle, .notice: break
        }
        guard spokenTurn else { return nil }
        if speaking { return .speaking }
        return responding ? .thinking : nil
    }

    var color: NSColor {
        switch self {
        case .listening: .systemGreen
        case .thinking: .systemOrange
        case .speaking: .controlAccentColor
        }
    }
}

enum CompanionPlacement {
    static let size: CGFloat = 14
    private static let reach = CGPoint(x: 16, y: -22)

    /// Where the window's origin goes (AppKit coordinates) so the dot sits down and to the right of `mouse`, kept whole on the display that holds the mouse.
    /// Nil when there are no displays. O(displays).
    static func origin(mouse: CGPoint, screens: [CGRect]) -> CGPoint? {
        guard let screen = screens.first(where: { $0.contains(mouse) }) ?? screens.first else { return nil }
        let wanted = CGPoint(x: mouse.x + reach.x, y: mouse.y + reach.y - size)
        return CGPoint(x: min(max(wanted.x, screen.minX), screen.maxX - size), y: min(max(wanted.y, screen.minY), screen.maxY - size))
    }

    /// AppKit's global space is anchored at the primary display's bottom-left, so one flip turns a Quartz point into it.
    static func cocoa(fromQuartz point: CGPoint, primaryHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: primaryHeight - point.y) }
}

/// A small dot that rides beside the mouse while Rick listens, thinks or speaks, and flies to what Rick points at. It never takes focus or a click, stays out of
/// Rick's own screenshots, and follows the mouse only while shown.
@MainActor
final class CursorCompanion {
    private static let followInterval: TimeInterval = 1.0 / 30
    private static let dwell: Duration = .seconds(1.6)

    private let panel: NSPanel
    private let dot = CALayer()
    private var state: CompanionState?
    private var monitors: [Any] = []
    private var screenWatcher: NSObjectProtocol?
    private var lastMove = 0.0
    private var hovering: Task<Void, Never>?

    init() {
        let size = CompanionPlacement.size
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        let view = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.wantsLayer = true
        view.setAccessibilityElement(false)
        dot.frame = view.bounds.insetBy(dx: 3, dy: 3)
        dot.cornerRadius = dot.frame.width / 2
        dot.borderColor = NSColor(white: 1, alpha: 0.9).cgColor
        dot.borderWidth = 1
        view.layer?.addSublayer(dot)
        panel.contentView = view
    }

    func show(_ next: CompanionState?) {
        guard next != state else { return }
        state = next
        guard let next else { return hide() }
        dot.backgroundColor = next.color.cgColor
        dot.removeAllAnimations()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let pulse = CABasicAnimation(keyPath: "transform.scale")
            pulse.fromValue = 1
            pulse.toValue = next == .speaking ? 1.35 : 1.18
            pulse.duration = next == .thinking ? 0.9 : 0.5
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            dot.add(pulse, forKey: "pulse")
        }
        if !panel.isVisible { follow(); panel.alphaValue = 1; panel.orderFrontRegardless(); track() }
    }

    /// Leads the eye to a point in global Quartz points. With reduced motion the dot appears there instead of travelling.
    func fly(to quartz: CGPoint) {
        guard state != nil, let primary = NSScreen.screens.first else { return }
        let target = CompanionPlacement.cocoa(fromQuartz: quartz, primaryHeight: primary.frame.height)
        guard let origin = CompanionPlacement.origin(mouse: target, screens: NSScreen.screens.map(\.frame)) else { return }
        hovering?.cancel()
        let frame = NSRect(origin: origin, size: panel.frame.size)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { panel.setFrame(frame, display: true) }
        else { NSAnimationContext.runAnimationGroup { $0.duration = 0.35; panel.animator().setFrame(frame, display: true) } }
        hovering = Task { [weak self] in
            try? await Task.sleep(for: Self.dwell)
            guard !Task.isCancelled else { return }
            self?.hovering = nil
            self?.follow()
        }
    }

    private func hide() {
        hovering?.cancel(); hovering = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        if let screenWatcher { NotificationCenter.default.removeObserver(screenWatcher) }
        screenWatcher = nil
        dot.removeAllAnimations()
        panel.orderOut(nil)
    }

    private func track() {
        guard monitors.isEmpty else { return }
        let moved: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        let tick: @Sendable (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.throttledFollow() } }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: moved, handler: tick) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: moved, handler: { tick($0); return $0 }) { monitors.append(local) }
        screenWatcher = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
    }

    private func throttledFollow() {
        let now = CACurrentMediaTime()
        guard now - lastMove >= Self.followInterval else { return }
        lastMove = now
        follow()
    }

    private func follow() {
        guard hovering == nil, let origin = CompanionPlacement.origin(mouse: NSEvent.mouseLocation, screens: NSScreen.screens.map(\.frame)) else { return }
        panel.setFrameOrigin(origin)
    }
}
