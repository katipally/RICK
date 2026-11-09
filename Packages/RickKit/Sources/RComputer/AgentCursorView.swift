import AppKit
import QuartzCore
import RCore

/// Rick's cursor as Core Animation layers: an upright accent arrow with a white outline and a glow in the arrow's own shape, a short tail, a click
/// ripple and a small chip. Everything is vector and `contentsScale` follows the screen, so it stays sharp on Retina. Layer space is points,
/// y up, with the arrow tip at `tip`; `body` sits at the tip so a press scales the arrow about its tip.
@MainActor
final class AgentCursorView: NSView {
    static let chipFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    static let chipHeight: CGFloat = 16
    private static let chipPad: CGFloat = 6
    private static let chipMark: CGFloat = 9
    private static let dot: CGFloat = 3
    private static let rickWidth: CGFloat = chipPad * 3 + chipMark + ceil(("Rick" as NSString).size(withAttributes: [.font: chipFont]).width)
    private static let typingWidth: CGFloat = chipPad * 2 + dot * 5
    static let chipSize = CGSize(width: max(rickWidth, typingWidth), height: chipHeight)
    static let surface = CursorSurface.layout(chip: chipSize)

    /// The arrow in its own space: tip at the origin, left edge vertical, pointing up and to the left like the system pointer.
    static let arrowPath: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: -17), CGPoint(x: 4.2, y: -13.2), CGPoint(x: 7, y: -19.6),
                                CGPoint(x: 9.8, y: -18.4), CGPoint(x: 7, y: -12.2), CGPoint(x: 12.6, y: -12)])
        path.closeSubpath()
        return path
    }()

    private let tail = CAShapeLayer()
    private let body = CALayer()
    private let glow = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let arrow = CAShapeLayer()
    private let chip = CALayer()
    private let chipMark = CAShapeLayer()
    private let chipText = CATextLayer()
    private let chipDots = (0..<3).map { _ in CAShapeLayer() }
    private var chipKind: CursorChip?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let root = layer ?? CALayer()
        let tip = Self.surface.tip
        for shape in [glow, edge, arrow] {
            shape.path = Self.arrowPath
            shape.lineJoin = .round
            body.addSublayer(shape)
        }
        body.position = tip
        tail.position = tip
        glow.shadowPath = Self.arrowPath
        glow.shadowOffset = .zero
        glow.shadowRadius = 6
        edge.fillColor = nil
        edge.lineWidth = 3.2
        arrow.lineWidth = 1.6
        root.addSublayer(tail)
        root.addSublayer(body)
        buildChip(root)
        restyle()
        applyScale()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); applyScale() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); restyle() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyScale() }

    // MARK: Look

    /// Resolves the accent and the appearance into layer colors, which do not follow either on their own.
    func restyle() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = effectiveAppearance.cgColor(NSColor.controlAccentColor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.fillColor = accent
        glow.shadowColor = accent
        glow.shadowOpacity = dark ? CursorLook.glowOpacity.dark : CursorLook.glowOpacity.light
        edge.strokeColor = NSColor.black.withAlphaComponent(CGFloat(dark ? CursorLook.edgeOpacity.dark : CursorLook.edgeOpacity.light)).cgColor
        arrow.fillColor = accent
        arrow.strokeColor = OverlayLook.cursorOutline.cgColor
        tail.fillColor = accent.copy(alpha: 0.22)
        CATransaction.commit()
    }

    private func applyScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        func apply(_ layer: CALayer) {
            layer.contentsScale = scale
            layer.sublayers?.forEach(apply)
        }
        if let layer { apply(layer) }
    }

    // MARK: Motion

    /// Draws the tail behind the tip from `offsets` (`MotionTail.offsets`), or clears it.
    func setTail(_ offsets: [CGPoint]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tail.path = Self.ribbon(offsets, width: 5)
        CATransaction.commit()
    }

    /// A filled strip along the path, widest at the tip and tapering to a point. Layer space: y up, so Quartz offsets flip.
    static func ribbon(_ offsets: [CGPoint], width: CGFloat) -> CGPath? {
        guard offsets.count > 1 else { return nil }
        var left: [CGPoint] = [], right: [CGPoint] = []
        for (index, point) in offsets.enumerated() {
            let before = offsets[max(index - 1, 0)], after = offsets[min(index + 1, offsets.count - 1)]
            let direction = CGVector(dx: after.x - before.x, dy: -(after.y - before.y))
            let length = max(hypot(direction.dx, direction.dy), .leastNonzeroMagnitude)
            let half = width / 2 * (1 - CGFloat(index) / CGFloat(offsets.count - 1))
            let normal = CGVector(dx: -direction.dy / length * half, dy: direction.dx / length * half)
            let center = CGPoint(x: point.x, y: -point.y)
            left.append(CGPoint(x: center.x + normal.dx, y: center.y + normal.dy))
            right.append(CGPoint(x: center.x - normal.dx, y: center.y - normal.dy))
        }
        let path = CGMutablePath()
        path.addLines(between: left + right.reversed())
        path.closeSubpath()
        return path
    }

    /// Hides the arrow and its tail while the user's own pointer is the one on screen, leaving the chip and the click ripple.
    func setArrowHidden(_ hidden: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.isHidden = hidden
        tail.isHidden = hidden
        CATransaction.commit()
    }

    /// A slow rise and settle while the cursor waits. The arrow never tilts.
    func setFloating(_ on: Bool) {
        guard on else { return body.removeAnimation(forKey: "float") }
        guard body.animation(forKey: "float") == nil else { return }
        let rise = CABasicAnimation(keyPath: "position.y")
        rise.isAdditive = true
        rise.fromValue = 0
        rise.toValue = 2.5
        rise.duration = 2
        rise.autoreverses = true
        rise.repeatCount = .infinity
        rise.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        body.add(rise, forKey: "float")
    }

    func setShown(_ shown: Bool, duration: TimeInterval) {
        guard let layer else { return }
        let target: Float = shown ? 1 : 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
        fade.toValue = target
        fade.duration = duration
        layer.opacity = target
        layer.add(fade, forKey: "fade")
    }

    /// A press: the arrow shrinks about its tip and springs back, and a ripple spreads from the click point. Without motion, one soft flash.
    func click(_ effects: CursorEffects) {
        if effects.squish {
            let press = CAKeyframeAnimation(keyPath: "transform.scale")
            let rest = 0.05, release = 0.12
            let total = rest + CursorLook.press + release
            press.values = [1, CursorLook.squishScale, CursorLook.squishScale, 1]
            press.keyTimes = [0, rest / total, (rest + CursorLook.press) / total, 1].map { NSNumber(value: $0) }
            press.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeInEaseOut)]
            press.duration = total
            body.add(press, forKey: "press")
        }
        let ring = CAShapeLayer()
        let radius = CursorSurface.reach - CursorSurface.margin
        ring.path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2), transform: nil)
        ring.fillColor = glow.fillColor
        ring.position = Self.surface.tip
        ring.opacity = 0
        ring.contentsScale = body.contentsScale
        layer?.insertSublayer(ring, below: body)
        let duration = effects.ripple ? CursorLook.ripple : 0.25
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = CursorLook.ripplePeak
        fade.toValue = 0
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        var animations: [CAAnimation] = [fade]
        if effects.ripple {
            let spread = CABasicAnimation(keyPath: "transform.scale")
            spread.fromValue = 0.25
            spread.toValue = 1
            spread.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animations.append(spread)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }

    // MARK: Chip

    private func buildChip(_ root: CALayer) {
        chip.anchorPoint = .zero
        chip.cornerRadius = Self.chipHeight / 2
        chip.backgroundColor = OverlayLook.badge.cgColor
        chip.borderColor = OverlayLook.badgeRim.cgColor
        chip.borderWidth = 0.5
        chip.opacity = 0
        chip.position = CursorSurface.chipOrigin(tip: Self.surface.tip, chip: Self.chipSize)
        chip.bounds = CGRect(origin: .zero, size: Self.chipSize)
        let mark = CGMutablePath()
        let unit = OverlayLook.badgeMarkShare * Self.chipMark / MarkGeometry.restSpan
        for dot in MarkGeometry.dots {
            let place = CGAffineTransform(translationX: Self.chipMark / 2, y: Self.chipMark / 2).scaledBy(x: unit, y: -unit)
                .translatedBy(x: dot.x - MarkGeometry.side / 2, y: dot.y - MarkGeometry.side / 2).scaledBy(x: dot.radius, y: dot.radius)
            mark.addPath(MarkGeometry.outline(variant: dot.variant), transform: place)
        }
        chipMark.path = mark
        chipMark.fillColor = OverlayLook.badgeText.cgColor
        chipMark.position = CGPoint(x: Self.chipPad, y: (Self.chipHeight - Self.chipMark) / 2)
        chipText.string = "Rick"
        chipText.font = Self.chipFont
        chipText.fontSize = Self.chipFont.pointSize
        chipText.foregroundColor = OverlayLook.badgeText.cgColor
        let textHeight = ceil(Self.chipFont.ascender - Self.chipFont.descender)
        chipText.frame = CGRect(x: Self.chipPad * 2 + Self.chipMark, y: (Self.chipHeight - textHeight) / 2, width: Self.chipSize.width, height: textHeight)
        chip.addSublayer(chipMark)
        chip.addSublayer(chipText)
        for (index, dot) in chipDots.enumerated() {
            dot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: Self.dot, height: Self.dot), transform: nil)
            dot.fillColor = OverlayLook.badgeText.cgColor
            dot.position = CGPoint(x: Self.chipPad + CGFloat(index) * Self.dot * 2, y: (Self.chipHeight - Self.dot) / 2)
            chip.addSublayer(dot)
        }
        chip.sublayers?.forEach { $0.isHidden = true }
        root.addSublayer(chip)
    }

    func setChip(_ kind: CursorChip?, effects: CursorEffects) {
        guard kind != chipKind || chip.opacity != (kind == nil ? 0 : 1) else { return }
        chipKind = kind
        chipMark.isHidden = kind != .rick
        chipText.isHidden = kind != .rick
        chipDots.forEach { $0.isHidden = kind != .typing }
        let width = kind == .typing ? Self.typingWidth : Self.rickWidth
        for (index, dot) in chipDots.enumerated() {
            dot.removeAnimation(forKey: "typing")
            guard kind == .typing, effects.float else { continue }
            let beat = CAKeyframeAnimation(keyPath: "opacity")
            beat.values = [0.35, 1, 0.35]
            beat.keyTimes = [0, 0.3, 0.6]
            beat.duration = 0.9
            beat.beginTime = CACurrentMediaTime() + Double(index) * 0.15
            beat.repeatCount = .infinity
            dot.add(beat, forKey: "typing")
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(effects.fadeIn)
        chip.bounds = CGRect(origin: .zero, size: CGSize(width: width, height: Self.chipHeight))
        chip.opacity = kind == nil ? 0 : 1
        CATransaction.commit()
    }
}

private extension NSAppearance {
    func cgColor(_ color: NSColor) -> CGColor {
        var resolved = color.cgColor
        performAsCurrentDrawingAppearance { resolved = color.cgColor }
        return resolved
    }
}
