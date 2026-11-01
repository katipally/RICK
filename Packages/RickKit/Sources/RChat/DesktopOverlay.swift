import AppKit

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

/// A separate, click-through agent cursor. It identifies Rick's actions; the
/// underlying public CGEvent driver still uses the shared foreground desktop.
@MainActor
final class DesktopOverlay: NSObject {
    private let cursor: NSPanel
    private let controls: NSPanel
    private let label = NSTextField(labelWithString: "Rick is using this app")
    private let cursorView = RickCursorView(frame: NSRect(origin: .zero, size: RickCursorView.size))
    private let stop: @MainActor @Sendable () -> Void
    private var visible = false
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
        background.layer?.cornerRadius = 16
        background.layer?.masksToBounds = true
        controls.contentView = background
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let hint = NSTextField(labelWithString: "Move mouse to take over · ⌃⌥Esc to stop")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .secondaryLabelColor
        let text = NSStackView(views: [label, hint])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 5
        let button = NSButton(title: "Stop", target: self, action: #selector(stopClicked))
        button.bezelStyle = .rounded
        button.contentTintColor = .systemRed
        let row = NSStackView(views: [text, button])
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16),
            row.topAnchor.constraint(equalTo: background.topAnchor, constant: 14),
            row.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -14)
        ])
    }

    func show(app: String) {
        label.stringValue = "Rick · \(app)"
        let width = (NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.screens.first)?.visibleFrame.width
        labelCap.constant = width.map { $0 * 0.3 } ?? .greatestFiniteMagnitude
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
                                                        visibleFrames: NSScreen.screens.map(\.visibleFrame), margin: 16) {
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
            try? await Task.sleep(for: .milliseconds(160))
            self?.cursorView.clicked = false
            self?.cursorView.needsDisplay = true
        }
    }

    func hide() {
        if let screenWatcher { NotificationCenter.default.removeObserver(screenWatcher) }
        screenWatcher = nil
        lastPoint = nil
        cursor.orderOut(nil)
        controls.orderOut(nil)
        visible = false
    }

    func coversControl(_ point: CGPoint) -> Bool {
        guard controls.isVisible, let primary = NSScreen.screens.first else { return false }
        return controls.frame.contains(OverlayGeometry.cocoaPoint(point, primaryHeight: primary.frame.height))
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
        NSColor(calibratedRed: 0.43, green: 0.42, blue: 1, alpha: clicked ? 0.20 : 0.06).setFill()
        halo.fill()
        if clicked {
            NSColor(calibratedRed: 0.66, green: 0.66, blue: 1, alpha: 0.7).setStroke()
            halo.lineWidth = 1.5; halo.stroke()
        }
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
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
        NSGradient(starting: NSColor(calibratedRed: 0.48, green: 0.51, blue: 1, alpha: 1),
                   ending: NSColor(calibratedRed: 0.23, green: 0.24, blue: 0.72, alpha: 1))?.draw(in: arrow, angle: -90)
        NSColor.white.withAlphaComponent(0.96).setStroke()
        arrow.lineWidth = 1.5
        arrow.lineJoinStyle = .round
        arrow.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let badge = NSBezierPath(roundedRect: NSRect(x: 49, y: 8, width: 45, height: 23), xRadius: 11.5, yRadius: 11.5)
        NSColor(calibratedWhite: 0.09, alpha: 0.94).setFill(); badge.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke(); badge.lineWidth = 0.7; badge.stroke()
        NSColor(calibratedRed: 0.64, green: 0.65, blue: 1, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 57, y: 17, width: 4, height: 4)).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white
        ]
        ("Rick" as NSString).draw(at: NSPoint(x: 65, y: 13), withAttributes: attributes)
    }
}
