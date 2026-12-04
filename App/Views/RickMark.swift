import AppKit
import RCore
import RDesign
import SwiftUI

/// Rick's mark on the Mac: the shared drawing in `RDesign`, paused while the panel's content is hidden or the app is dormant.
struct RickMark: View {
    private let state: RickMarkState?
    private let live: (() -> RickMarkState)?
    private let color: Color
    private let aspect: CGFloat
    @Environment(\.rickContentHidden) private var hidden
    private let activity = RickActivity.shared

    init(state: RickMarkState = .idle, color: Color = .rickTextPrimary) {
        self.state = state
        live = nil
        self.color = color
        aspect = 1
    }

    /// For a state that changes every frame, like the voice's bands: `state` is read from the mark's own timeline, so the views around it never redraw for it.
    init(live state: @escaping () -> RickMarkState, color: Color = .rickTextPrimary, aspect: CGFloat = 1) {
        self.state = nil
        live = state
        self.color = color
        self.aspect = aspect
    }

    var body: some View {
        let paused = hidden || activity.dormant
        if let live {
            RickMarkDrawing(live: live, color: color, aspect: aspect, paused: paused, frameInterval: slowest(RickMotion.Mark.voiceFrameInterval), rendersAsynchronously: true)
        } else if let state {
            RickMarkDrawing(state: state, color: color, paused: paused, frameInterval: frameInterval(for: state.kind), rendersAsynchronously: true)
        }
    }

    /// A state never draws faster than the screen's pace, so Low Power Mode slows a voice that would otherwise run at 60.
    private func slowest(_ interval: TimeInterval) -> TimeInterval { max(interval, activity.frameInterval) }

    private func frameInterval(for kind: RickMarkState.Kind) -> TimeInterval {
        switch kind {
        case .idle: slowest(RickMotion.Mark.idleFrameInterval)
        case .listening, .speaking, .working, .needsYou: slowest(RickMotion.Mark.voiceFrameInterval)
        case .complete, .error: slowest(RickMotion.Mark.calmFrameInterval)
        }
    }
}

extension NSImage {
    /// The resting mark as a template image, for the menu bar: one color, so the system tints it for light, dark and a highlighted item.
    static func rickMark(side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { bounds in
            NSColor.black.setFill()
            let unit = min(bounds.width, bounds.height) / MarkGeometry.restSpan
            for dot in MarkGeometry.dots {
                var place = CGAffineTransform(translationX: bounds.midX, y: bounds.midY).scaledBy(x: unit, y: unit)
                    .translatedBy(x: dot.x - MarkGeometry.side / 2, y: dot.y - MarkGeometry.side / 2).scaledBy(x: dot.radius, y: dot.radius)
                if let placed = MarkGeometry.outline(variant: dot.variant).copy(using: &place) { NSBezierPath(cgPath: placed).fill() }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
