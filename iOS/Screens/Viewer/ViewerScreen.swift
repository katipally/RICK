import RCore
import RDesign
import RPhone
import SwiftUI

/// The Mac's screen or a task's window, full screen. The frame fits and letterboxes, pinch zooms up to 4x the fit, a drag pans when zoomed and a double tap toggles fit and 1:1.
/// While the phone drives the Mac, the canvas gestures become a trackpad or direct touch (`GestureInterpreter`, `ControlPad`) and the key bar appears above the keyboard.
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
    @AppStorage("rick.control.direct") private var direct = false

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

    var body: some View {
        ZStack {
            Color.rickNotch.ignoresSafeArea()
                .onGeometryChange(for: CGFloat.self) { max($0.size.width, $0.size.height) } action: { viewer.resize(longSide: $0, scale: displayScale) }
            canvas
            if viewer.pixelSize == nil { panel }
        }
        .safeAreaInset(edge: .top, spacing: 0) { topBar }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .background { KeyboardCapture(active: driving && !pad.composing, softKeyboard: pad.keyboard) { pad.key($0) }.frame(width: 0, height: 0) }
        .onAppear { pad.viewer = viewer }
        .onChange(of: driving) { pad.reset() }
        .preferredColorScheme(.dark)
        .onChange(of: viewer.linkUp) { viewer.linkChanged() }
        .sensoryFeedback(RickHaptic.medium, trigger: viewer.control)
        .sensoryFeedback(RickHaptic.snap, trigger: pad.clicks)
        .sensoryFeedback(RickHaptic.medium, trigger: pad.holds)
        .liveWhilePresented(running != nil, work: app.work)
    }

    // MARK: frame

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
        .ignoresSafeArea(.container)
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
        var next = committed
        (next.container, next.content) = (base.container, base.content)
        committed = change(next)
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
        var next = committed
        (next.container, next.content) = (base.container, base.content)
        pad.handle(intent, in: &next, direct: direct)
        if next != committed { committed = next }
    }

    // MARK: chrome

    private var bottomBar: some View {
        VStack(spacing: 0) {
            driveBar
            if driving { KeyBar(pad: pad) }
            if let running { stopBar(running) }
        }
    }

    @ViewBuilder private var driveBar: some View {
        switch viewer.control {
        case .phone:
            driveRow {
                Button { viewer.requestControl(take: false) } label: { Text("Give back").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                    .buttonStyle(.rick(.secondary))
                RickGlassIconButton(systemName: direct ? "hand.tap" : "cursorarrow.motionlines", label: direct ? "Direct touch" : "Trackpad mode") { direct.toggle() }
            }
        case .local:
            driveRow {
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text("Mac in use").font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                    if let reason = viewer.controlReason, !reason.isEmpty { Text(verbatim: reason).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
                }
                .padding(.horizontal, RickSpacing.md)
                .padding(.vertical, RickSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .rickBarGlass(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
            }
        case .idle, .agent:
            if viewer.condition == .live || viewer.condition == .lowQuality {
                driveRow {
                    Button { viewer.requestControl(take: true) } label: { Text("Take over").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                        .buttonStyle(.rick(.primary))
                }
            }
        }
    }

    private func driveRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: RickSpacing.sm) { content() }
            .padding(.horizontal, RickSpacing.md)
            .padding(.bottom, RickSpacing.sm)
    }

    private var topBar: some View {
        let look: ViewerModel.Condition.Look = driving ? ("You're driving", "cursorarrow.rays", .success) : viewer.condition.look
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
        let look = condition.look
        let message = condition == .unreachable ? viewer.unreachable : condition.message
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
        case .sensitive: ("Sensitive app hidden", "eye.slash", .warning)
        case .noPermission: ("Needs permission", "exclamationmark.triangle.fill", .warning)
        case .noTask: ("No task", "moon.zzz", .neutral)
        case .unreachable: ("Not reachable", "wifi.slash", .error)
        }
    }

    /// What to do about it. Not reachable explains itself through `ViewerModel.unreachable`, which knows why.
    var message: LocalizedStringKey? {
        switch self {
        case .reconnecting: "The stream went quiet. Asking your Mac again."
        case .locked: "Unlock your Mac to see it here."
        case .sensitive: "Rick hides this app's window. It shows again when you switch away."
        case .noPermission: "Turn on Screen Recording for Rick in System Settings on your Mac."
        case .noTask: "Nothing to watch right now. The window shows up while a task runs on your Mac."
        case .connecting, .live, .lowQuality, .paused, .unreachable: nil
        }
    }
}
