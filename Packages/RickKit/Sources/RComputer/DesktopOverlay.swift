import AppKit
import RCore

/// Screen math for the cursor and Stop panel. Quartz points have a top-left origin on the primary display;
/// AppKit's have a bottom-left origin. Other displays can sit at negative coordinates in both.
enum OverlayGeometry {
    static func cocoaPoint(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: primaryHeight - point.y) }

    /// The point itself when a display holds it, otherwise the nearest point on the nearest display.
    static func clamped(_ point: CGPoint, to screens: [CGRect]) -> CGPoint {
        guard !screens.contains(where: { $0.contains(point) }) else { return point }
        func nearest(_ rect: CGRect) -> CGPoint {
            CGPoint(x: min(max(point.x, rect.minX), rect.maxX - 1), y: min(max(point.y, rect.minY), rect.maxY - 1))
        }
        return screens.map(nearest).min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }

    /// Top-right of the visible area of the display holding `mouse` (the first display if none does), kept fully on that display.
    static func controlsOrigin(size: CGSize, mouse: CGPoint, visibleFrames: [CGRect], margin: CGFloat) -> CGPoint? {
        guard let area = visibleFrames.first(where: { $0.contains(mouse) }) ?? visibleFrames.first else { return nil }
        return CGPoint(x: max(area.minX, area.maxX - size.width - margin), y: max(area.minY, area.maxY - size.height - margin))
    }
}

/// The overlay's look, as AppKit values. The app's Theme.swift cannot be imported here, so the few roles the overlay needs are mirrored
/// in this one place: change them together with the Rick tokens they name.
enum OverlayLook {
    /// RickSpacing.xs, .md and .lg.
    static let tight: CGFloat = 6, gap: CGFloat = 12, inset: CGFloat = 16
    /// RickRadius.card.
    static let controlsRadius: CGFloat = 12
    /// The Stop and status panel never grows wider than this share of the display, so a long app name truncates.
    static let controlsWidthShare: CGFloat = 0.3
    static let pulse = Duration.milliseconds(160)

    /// A system text style at `weight`, so the overlay follows the text size like the Rick fonts it mirrors.
    static func font(_ style: NSFont.TextStyle, weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: NSFont.preferredFont(forTextStyle: style).pointSize, weight: weight)
    }

    /// Color.rickError: light and dark values of one role.
    static let error = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 1, green: 0.45, blue: 0.45, alpha: 1) : NSColor(srgbRed: 0.78, green: 0.12, blue: 0.12, alpha: 1)
    }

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

/// A separate, click-through agent cursor. It identifies Rick's actions; the
/// underlying public CGEvent driver still uses the shared foreground desktop.
@MainActor
final class DesktopOverlay: NSObject {
    private let cursor: NSPanel
    private let controls: NSPanel
    private let label = NSTextField(labelWithString: String(localized: "Rick is using this app", bundle: .module, comment: "Floating control shown while Rick works in an app"))
    private let cursorView = RickCursorView(frame: NSRect(origin: .zero, size: RickCursorView.size))
    private let stop: @MainActor @Sendable () -> Void
    private var visible = false
    private var finished = false
    private var lastPoint: CGPoint?
    private var screenWatcher: NSObjectProtocol?
    private let labelCap: NSLayoutConstraint

    init(stop: @escaping @MainActor @Sendable () -> Void) {
        self.stop = stop
        cursor = NSPanel(contentRect: NSRect(origin: .zero, size: RickCursorView.size),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        controls = NSPanel(contentRect: .zero,
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        labelCap = label.widthAnchor.constraint(lessThanOrEqualToConstant: .greatestFiniteMagnitude)
        super.init()
        labelCap.isActive = true
        for panel in [cursor, controls] {
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.sharingType = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
        }
        cursor.ignoresMouseEvents = true
        cursor.hasShadow = false
        cursor.contentView = cursorView
        cursorView.setAccessibilityElement(false)

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = OverlayLook.controlsRadius
        background.layer?.masksToBounds = true
        controls.contentView = background
        label.font = OverlayLook.font(.callout, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let hint = NSTextField(labelWithString: String(localized: "Move mouse to take over · ⌃⌥Esc to stop", bundle: .module, comment: "Floating control shown while Rick works in an app"))
        hint.font = OverlayLook.font(.footnote)
        hint.textColor = .secondaryLabelColor
        let text = NSStackView(views: [label, hint])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = OverlayLook.tight
        let button = NSButton(title: String(localized: "Stop", bundle: .module, comment: "Button on the control shown while Rick works in an app"), target: self, action: #selector(stopClicked))
        button.bezelStyle = .rounded
        button.contentTintColor = OverlayLook.error
        let row = NSStackView(views: [text, button])
        row.spacing = OverlayLook.gap
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: OverlayLook.inset),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -OverlayLook.inset),
            row.topAnchor.constraint(equalTo: background.topAnchor, constant: OverlayLook.gap),
            row.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -OverlayLook.gap)
        ])
    }

    func show(app: String) {
        finished = false
        label.stringValue = String(localized: "Rick · \(app)", bundle: .module, comment: "Floating control shown while Rick works in an app; the argument is the app name")
        let width = (NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.screens.first)?.visibleFrame.width
        labelCap.constant = width.map { $0 * OverlayLook.controlsWidthShare } ?? .greatestFiniteMagnitude
        controls.setContentSize(controls.contentView?.fittingSize ?? .zero)
        if !visible {
            placeControls()
            controls.orderFrontRegardless()
            visible = true
            screenWatcher = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            }
        }
    }

    func move(to point: CGPoint) {
        guard !finished else { return }
        lastPoint = point
        placeCursor(point)
    }

    private func placeCursor(_ point: CGPoint) {
        let frames = NSScreen.screens.map(\.frame)
        guard let primary = frames.first else { return }
        let cocoa = OverlayGeometry.clamped(OverlayGeometry.cocoaPoint(point, primaryHeight: primary.height), to: frames)
        // Align the exact arrow tip to the actual input point; decoration never
        // changes the action coordinate or intercepts clicks.
        cursor.setFrameOrigin(NSPoint(x: cocoa.x - RickCursorView.tip.x, y: cocoa.y - RickCursorView.tip.y))
        cursor.orderFrontRegardless()
    }

    private func placeControls() {
        if let origin = OverlayGeometry.controlsOrigin(size: controls.frame.size, mouse: NSEvent.mouseLocation,
                                                        visibleFrames: NSScreen.screens.map(\.visibleFrame), margin: OverlayLook.inset) {
            controls.setFrameOrigin(origin)
        }
    }

    private func screensChanged() {
        guard visible else { return }
        placeControls()
        if let lastPoint { placeCursor(lastPoint) }
    }

    func pulse() {
        cursorView.clicked = true
        cursorView.needsDisplay = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: OverlayLook.pulse)
            self?.cursorView.clicked = false
            self?.cursorView.needsDisplay = true
        }
    }

    func hide() {
        finished = true
        if let screenWatcher { NotificationCenter.default.removeObserver(screenWatcher) }
        screenWatcher = nil
        lastPoint = nil
        cursor.orderOut(nil)
        controls.orderOut(nil)
        visible = false
    }

    @objc private func stopClicked() { hide(); stop() }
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
