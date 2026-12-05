import RCore
import RDesign
import RPhone
import SwiftUI

/// The Mac's screen or a task's window, under the top bar and the control bar. The frame fits the whole canvas, which the keyboard never shrinks, so zoom and pan work with it open. The bars and the keyboard only cover
/// part of it (`Viewport.covered`): the picture centers and stays in what is left. Pinch zooms up to 4x the fit, a drag pans when zoomed and a double tap toggles fit and 1:1.
/// While the phone drives the Mac, the canvas gestures become a trackpad (`GestureInterpreter`, `ControlPad`) and the control bar (`ControlBar`) offers the mode switch, the key row, shortcuts and right click.
/// It asks the Mac for frames only while it is open (`ViewerModel`), and closing it stops them.
struct ViewerScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var committed = Viewport(container: .zero, content: .zero)
    @GestureState private var pinch = Pinch()
    @GestureState private var drag = CGSize.zero
    @State private var failure: String?
    @State private var pad = ControlPad()
    @AppStorage("rick.control.mode") private var mode = ControlMode.trackpad
    /// Where the canvas sits on screen, and the edges the bars and the keyboard leave of it, all in window coordinates.
    @State private var stageFrame = CGRect.zero
    @State private var topEdge: CGFloat = 0
    @State private var bottomEdge = CGFloat.infinity

    /// The Mac's own pointer is about this tall in its points. Drawn smaller than `minPointerHeight` on the phone, it would be hard to find.
    private static let macPointerHeight: CGFloat = 17
    private static let minPointerHeight: CGFloat = 20

    private struct Pinch {
        var factor: CGFloat = 1
        var anchor = CGPoint.zero
    }

    private var viewer: ViewerModel { app.viewer }

    /// The task being watched, while it still runs.
    private var running: MacTaskView? {
        guard viewer.target == .task, let id = viewer.task else { return nil }
        return app.work.snapshot.tasks.first { $0.id == id && !$0.state.isTerminal }
    }

    private var driving: Bool { viewer.control == .phone }

    private var locked: Bool { viewer.condition == .locked }

    /// Rick's browser with nothing open says so, rather than "No task".
    private var browserIdle: Bool { viewer.target == .browser && viewer.condition == .noTask }

    private var look: ViewerModel.Condition.Look { browserIdle ? ("Nothing open", "globe", .neutral) : viewer.condition.look }

    private var covered: Viewport.Covered {
        Viewport.Covered(top: max(topEdge - stageFrame.minY, 0), bottom: max(stageFrame.maxY - bottomEdge, 0))
    }

    var body: some View {
        ZStack {
            Color.rickNotch.ignoresSafeArea()
                .onGeometryChange(for: CGFloat.self) { max($0.size.width, $0.size.height) } action: { viewer.resize(longSide: $0, scale: displayScale) }
            canvas
            chrome
        }
        .background { KeyboardCapture(active: driving && !pad.composing, softKeyboard: mode == .keyboard, secure: locked) { pad.key($0, repeating: $1) }.frame(width: 0, height: 0) }
        .onAppear { pad.viewer = viewer }
        .onChange(of: driving) { pad.reset() }
        .onChange(of: driving && locked) { _, typing in if typing { mode = .keyboard } }
        .onChange(of: covered) { revealPointer() }
        .preferredColorScheme(.dark)
        .onChange(of: viewer.linkUp) { viewer.linkChanged() }
        .sensoryFeedback(RickHaptic.medium, trigger: viewer.control)
        .sensoryFeedback(RickHaptic.snap, trigger: pad.clicks)
        .sensoryFeedback(RickHaptic.medium, trigger: pad.holds)
        .liveWhilePresented(running != nil, work: app.work)
    }

    // MARK: frame

    /// Bars over the canvas, not beside it. What they leave, with the keyboard, is measured here and handed to the viewport.
    private var chrome: some View {
        VStack(spacing: 0) {
            topBar.onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { topEdge = $0 }
            if viewer.pixelSize == nil { panel.frame(maxHeight: .infinity) } else { Spacer(minLength: 0) }
            bottomBar.onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { bottomEdge = $0 }
        }
    }

    private var canvas: some View {
        GeometryReader { proxy in
            if let pixels = viewer.pixelSize {
                let base = base(for: pixels, in: proxy.size)
                let view = base.zoomed(by: pinch.factor, about: pinch.anchor).panned(by: drag)
                picture
                    .frame(width: view.size.width, height: view.size.height)
                    .offset(x: view.offset.x, y: view.offset.y)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .clipped()
                    .contentShape(Rectangle())
                    .gesture(gesture(from: base), including: driving ? .subviews : .all)
                    .overlay { if driving { controlLayer(view, base: base) } }
                    .accessibilityLabel(Text("Your Mac's screen"))
                    .accessibilityAddTraits(.isImage)
            }
        }
        .ignoresSafeArea(.keyboard)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stageFrame = $0 }
    }

    @ViewBuilder private var picture: some View {
        if viewer.videoSize != nil {
            VideoView(video: viewer.renderer.layer)
        } else if let image = viewer.image {
            Image(decorative: image, scale: displayScale).resizable().interpolation(.high)
        }
    }

    private func base(for pixels: CGSize, in container: CGSize) -> Viewport {
        var base = committed
        base.container = container
        base.content = CGSize(width: pixels.width / displayScale, height: pixels.height / displayScale)
        base.covered = covered
        return base
    }

    private func gesture(from base: Viewport) -> some Gesture {
        let zoom = MagnifyGesture()
            .updating($pinch) { value, state, _ in state = Pinch(factor: value.magnification, anchor: value.startLocation) }
            .onEnded { value in commit(base) { $0.zoomed(by: value.magnification, about: value.startLocation) } }
        let pan = DragGesture()
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in commit(base) { $0.panned(by: value.translation) } }
        let toggle = SpatialTapGesture(count: 2)
            .onEnded { tap in withAnimation(RickMotion.animation(.snap, reduceMotion: reduceMotion)) { committed = base.toggled(about: tap.location) } }
        return zoom.simultaneously(with: pan).simultaneously(with: toggle)
    }

    /// A pinch and a drag end together, so each builds on what the other left, not on the view they both started from.
    private func commit(_ base: Viewport, _ change: (Viewport) -> Viewport) {
        committed = change(committed.adopting(base))
    }

    /// The keyboard or a bar came up over the pointer: the view follows it out.
    private func revealPointer() {
        guard driving, let pixels = viewer.pixelSize else { return }
        var next = base(for: pixels, in: stageFrame.size)
        pad.reveal(in: &next)
        if next != committed { committed = next }
    }

    // MARK: control

    private func controlLayer(_ view: Viewport, base: Viewport) -> some View {
        let tip = pad.position(in: view.content)
        let height = max(Self.minPointerHeight, Self.macPointerHeight * view.scale)
        return ZStack(alignment: .topLeading) {
            TouchSurface(handle: { control($0, base: base) }, onFrame: { pad.frame($0) })
            PointerArrow()
                .fill(Color.rickOnAccent)
                .overlay { PointerArrow().stroke(Color.rickNotch, lineWidth: RickSize.hairline) }
                .frame(width: height * 0.7, height: height)
                .offset(x: view.offset.x + tip.x * view.scale, y: view.offset.y + tip.y * view.scale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// The viewport is read again for every intent, since one touch callback can bring several.
    private func control(_ intent: GestureInterpreter.Intent, base: Viewport) {
        var next = committed.adopting(base)
        pad.handle(intent, in: &next)
        if next != committed { committed = next }
    }

    // MARK: chrome

    private var bottomBar: some View {
        VStack(spacing: 0) {
            ControlBar(pad: pad, driver: viewer.control, reason: viewer.controlReason, canTake: viewer.condition.allowsControl, locked: locked, mode: $mode) { viewer.requestControl(take: $0) }
            if let running { stopBar(running) }
        }
    }

    private var topBar: some View {
        let look: ViewerModel.Condition.Look = driving ? ("You're driving", "cursorarrow.rays", .success) : self.look
        return RickGlassGroup {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.md) { close; titles; chip(look) }
                VStack(alignment: .leading, spacing: RickSpacing.sm) {
                    HStack(spacing: RickSpacing.md) { close; Spacer(minLength: RickSpacing.md); chip(look) }
                    titles
                }
            }
        }
        .padding(RickSpacing.md)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var close: some View {
        RickGlassIconButton(systemName: "xmark", label: "Close") { viewer.close() }
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            Text(verbatim: viewer.appName ?? app.work.mac?.name ?? String(localized: "Your Mac"))
                .font(.rickRowEmphasis)
                .foregroundStyle(Color.rickTextPrimary)
            if let title = viewer.windowTitle, !title.isEmpty {
                Text(verbatim: title).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .padding(.horizontal, RickSpacing.md)
        .padding(.vertical, RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
    }

    private func chip(_ look: ViewerModel.Condition.Look) -> some View {
        Label(look.title, systemImage: look.symbol)
            .font(.rickCaptionMedium)
            .foregroundStyle(look.tone.color)
            .fixedSize()
            .padding(.horizontal, RickSpacing.md)
            .padding(.vertical, RickSpacing.sm)
            .rickBarGlass(Capsule())
            .accessibilityElement(children: .combine)
    }

    private func stopBar(_ task: MacTaskView) -> some View {
        VStack(spacing: RickSpacing.sm) {
            SheetFailure(text: failure)
            Button(role: .destructive) {
                Task {
                    await app.work.cancel(task.id)
                    failure = app.work.failure
                }
            } label: {
                Text(task.cancelRequested ? "Stopping" : "Stop task").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.destructive))
            .disabled(task.cancelRequested)
        }
        .padding(RickSpacing.md)
    }

    // MARK: nothing to show

    private var panel: some View {
        let condition = viewer.condition
        let message: LocalizedStringKey? = condition == .unreachable ? viewer.unreachable : browserIdle ? "Rick's browser on your Mac has nothing open."
            : (viewer.state?.reason ?? "").isEmpty ? condition.message : nil
        let content = VStack(spacing: RickSpacing.md) {
            if condition == .connecting || condition == .reconnecting {
                ProgressView().tint(Color.rickTextSecondary)
            } else {
                Image(systemName: look.symbol).font(Font.rickIcon.weight(.light)).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
            }
            Text(look.title).font(.rickRow).foregroundStyle(Color.rickTextSecondary)
            if let message { Text(message).font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
            if let reason = viewer.state?.reason, !reason.isEmpty { Text(verbatim: reason).font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
        }
        .multilineTextAlignment(.center)
        .padding(RickSpacing.xl)
        .frame(maxWidth: RickSize.sheetMax)
        return ViewThatFits(in: .vertical) {
            content
            ScrollView { content }.scrollBounceBehavior(.basedOnSize)
        }
        .accessibilityElement(children: .combine)
    }
}

extension ViewerModel.Condition {
    typealias Look = (title: LocalizedStringKey, symbol: String, tone: RickTone)

    var look: Look {
        switch self {
        case .connecting: ("Connecting", "ellipsis.circle", .neutral)
        case .reconnecting: ("Reconnecting", "arrow.triangle.2.circlepath", .warning)
        case .live: ("Live", "circle.fill", .success)
        case .lowQuality: ("Live, low quality", "circle.fill", .warning)
        case .paused: ("Paused", "pause.circle", .neutral)
        case .locked: ("Mac locked", "lock.fill", .warning)
        case .noPermission: ("Needs permission", "exclamationmark.triangle.fill", .warning)
        case .noTask: ("No task", "moon.zzz", .neutral)
        case .unreachable: ("Not reachable", "wifi.slash", .error)
        }
    }

    /// What to do about it. Not reachable explains itself through `ViewerModel.unreachable`, which knows why, and a locked Mac through the hint on the control bar.
    var message: LocalizedStringKey? {
        switch self {
        case .reconnecting: "The stream went quiet. Asking your Mac again."
        case .noPermission: "Turn on Screen Recording for Rick in System Settings on your Mac."
        case .noTask: "Nothing to watch right now. The window shows up while a task runs on your Mac."
        case .connecting, .live, .lowQuality, .paused, .locked, .unreachable: nil
        }
    }
}
