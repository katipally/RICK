import RDesign
import SwiftUI

private struct RickMarkCoveredKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// A screen sets this on the marks it draws while something opaque to them (a sheet, a pushed page, the viewer) sits over it, so their clocks stop until it is uncovered.
    var rickMarkCovered: Bool {
        get { self[RickMarkCoveredKey.self] }
        set { self[RickMarkCoveredKey.self] = newValue }
    }
}

/// Rick's mark on the phone: the shared drawing in `RDesign`, in a square of `size` points that grows with text size.
/// Idle breathes on a ring for two breaths and then rests. Its clock runs only while the scene is active, nothing covers it and a state moves, and under Reduce Motion, Low Power Mode or a serious thermal state nothing travels, breathes or morphs.
/// Reverting complete or error to idle after a beat is the caller's to do. The mark is decorative: the view around it speaks the state.
struct RickMarkView: View {
    private let state: RickMarkState
    /// For a state that changes every frame, like a voice's level: read from the mark's own timeline, so the views around it never redraw for it.
    private let live: (() -> RickMarkState)?
    private let aspect: CGFloat
    private let color: Color
    @ScaledMetric private var side: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.rickMarkCovered) private var covered
    private let performance = PerformanceMode.shared

    /// How long idle breathes after it begins: whole cycles, so it ends at its rest pose.
    private static let idleBreathing = 2 * RickMotion.Mark.breathPeriod

    init(state: RickMarkState = .idle, size: CGFloat, color: Color = .rickTextPrimary) {
        self.state = state
        live = nil
        aspect = 1
        self.color = color
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    /// A square `size` tall and `aspect` times as wide, whose state `live` reads every frame. Listening spreads its row across the width.
    init(live state: @escaping () -> RickMarkState, size: CGFloat, aspect: CGFloat = 1, color: Color = .rickTextPrimary) {
        self.state = .idle
        live = state
        self.aspect = aspect
        self.color = color
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        drawing
            .frame(width: side * aspect, height: side)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var drawing: some View {
        if let live {
            RickMarkDrawing(live: live, color: color, aspect: aspect, paused: scenePhase != .active || covered, still: performance.constrained, rendersAsynchronously: true)
        } else {
            RickMarkDrawing(state: state, color: color, paused: scenePhase != .active || covered, still: performance.constrained, frameInterval: RickMotion.Mark.motionFrameInterval,
                            idleBreathing: Self.idleBreathing, rendersAsynchronously: true)
        }
    }
}
