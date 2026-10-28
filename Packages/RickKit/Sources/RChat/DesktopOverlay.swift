import AppKit

/// A separate, click-through agent cursor. It identifies Rick's actions; the
/// underlying public CGEvent driver still uses the shared foreground desktop.
@MainActor
final class DesktopOverlay: NSObject {
    private let cursor: NSPanel
    private let controls: NSPanel
    private let label = NSTextField(labelWithString: "Rick is using this app")
    private let cursorView = RickCursorView(frame: NSRect(x: 0, y: 0, width: 104, height: 80))
    private let stop: @MainActor @Sendable () -> Void
    private var visible = false

    init(stop: @escaping @MainActor @Sendable () -> Void) {
        self.stop = stop
        cursor = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 104, height: 80),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        controls = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 72),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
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

        let background = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 340, height: 72))
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 16
        background.layer?.masksToBounds = true
        controls.contentView = background
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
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
            row.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 54)
        ])
    }

    func show(app: String) {
        label.stringValue = "Rick · \(app)"
        if !visible {
            let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.screens.first
            if let screen {
                controls.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - 356, y: screen.visibleFrame.maxY - 88))
            }
            controls.orderFrontRegardless()
            visible = true
        }
    }

    func move(to point: CGPoint) {
        let cocoa = Self.cocoaPoint(point)
        // Align the exact arrow tip to the actual input point; decoration never
        // changes the action coordinate or intercepts clicks.
        cursor.setFrameOrigin(NSPoint(x: cocoa.x - RickCursorView.tip.x, y: cocoa.y - RickCursorView.tip.y))
        cursor.orderFrontRegardless()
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
        cursor.orderOut(nil)
        controls.orderOut(nil)
        visible = false
    }

    func coversControl(_ point: CGPoint) -> Bool {
        controls.isVisible && controls.frame.contains(Self.cocoaPoint(point))
    }

    static func cocoaPoint(_ point: CGPoint) -> CGPoint {
        // AppKit's global origin is the primary display bottom-left. Quartz uses
        // its top-left; other displays may have negative x or y in either system.
        CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
    }

    @objc private func stopClicked() { hide(); stop() }
}

@MainActor
final class RickCursorView: NSView {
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
