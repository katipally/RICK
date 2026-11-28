import RDesign
import SwiftUI

/// Rick's mark on the phone: the shared drawing in `RDesign`, in a square of `size` points that grows with text size.
/// Idle breathes on a ring for two breaths and then rests. Its clock runs only while the scene is active and a state moves, and under Reduce Motion or Low Power Mode nothing travels, breathes or morphs.
/// Reverting complete or error to idle after a beat is the caller's to do. The mark is decorative: the view around it speaks the state.
struct RickMarkView: View {
    private let state: RickMarkState
    private let color: Color
    @ScaledMetric private var side: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    /// How long idle breathes after it begins: whole cycles, so it ends at its rest pose.
    private static let idleBreathing = 2 * RickMotion.Mark.breathPeriod

    init(state: RickMarkState = .idle, size: CGFloat, color: Color = .rickTextPrimary) {
        self.state = state
        self.color = color
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        RickMarkDrawing(state: state, color: color, paused: scenePhase != .active, still: lowPower, frameInterval: RickMotion.Mark.motionFrameInterval,
                        idleBreathing: Self.idleBreathing, rendersAsynchronously: true)
            .frame(width: side, height: side)
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            .accessibilityHidden(true)
    }
}
