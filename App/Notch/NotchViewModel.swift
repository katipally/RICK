import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class NotchViewModel {
    enum State { case closed, open }
    enum Tab: String, CaseIterable, Identifiable {
        case chats, routines, connections, settings
        var id: String { rawValue }
        var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
        var symbol: String {
            switch self { case .chats: "bubble.left.and.text.bubble.right"; case .routines: "repeat"; case .connections: "puzzlepiece.extension"; case .settings: "gearshape" }
        }
        var label: String {
            switch self { case .chats: String(localized: "Chats"); case .routines: String(localized: "Routines"); case .connections: String(localized: "Connections"); case .settings: String(localized: "Settings") }
        }
    }
    /// The Chats tab shows the current conversation or the list of chats.
    enum ChatsMode { case live, list }
    private(set) var state: State = .closed
    /// Opened by Rick, not the user, and not touched since. Such a panel never takes the keyboard and collapses after the reply.
    private(set) var isAutoOpened = false
    /// Opened by the pointer on a closed notch while Rick works or a reply shows in the pill, to read the live chat. It takes no keyboard like an auto-opened one, but closes when the pointer leaves, even mid-run.
    private(set) var isPeeking = false
    /// Closed by a send, not by the user's choice for the run.
    private(set) var closedBySend = false
    /// After a send closes the notch under the pointer, hover cannot reopen it until the pointer has left it once.
    private(set) var hoverSuppressed = false
    var selectedTab = Tab.chats
    /// First-run setup shows in place of the tabs until it is finished or skipped.
    var isOnboarding = false
    var onboardingStep = OnboardingStep.welcome
    /// The last change of tab moved to a later one, which the content swap slides toward.
    private(set) var tabForward = true
    private(set) var chatsMode = ChatsMode.live
    /// A task a notification asked to see; the Chats tab takes it and clears it.
    var taskFocus: String?
    /// Something outside the panel, such as a suggestion, asked to see Routines > Memory; the panel shows it and clears this.
    var memoryRequested = false
    /// Something outside the panel, such as a reminder's notification, asked to see Reminders; the Routines tab shows them and clears this.
    var remindersRequested = false
    private(set) var closedNotchSize: CGSize
    private(set) var screenFrame: CGRect
    private(set) var visibleFrame: CGRect
    private(set) var isCompactResting = false
    private(set) var isExternalDisplay: Bool
    private(set) var displayID: CGDirectDisplayID
    private(set) var hasPhysicalNotch: Bool
    /// True from the first animated resting change until the shape settles; the window stays large meanwhile.
    private(set) var isTransitioning = false
    private(set) var measuredTrayHeight: CGFloat?
    var homeBodyHeight: CGFloat?
    /// Widest line of the current exchange, unwrapped and capped at the reading width. Nil until measured.
    var homeBodyWidth: CGFloat?
    /// Height added to the live chat while the user browses earlier messages; zero when following the latest.
    private(set) var homeHistoryExtra: CGFloat = 0
    var onStateChange: (() -> Void)?
    let attachCard = AttachCard()
    /// An approval card is showing under the panel, so the zone the pointer counts as inside reaches down to the canvas.
    var showsCard = false
    /// The `@` list is showing under the composer, so the zone the pointer counts as inside reaches down to the canvas, and Home leaves it room.
    private(set) var mentionOpen = false
    /// How many dialogs, confirmations or sheets are up over the panel. While any is, the panel stays open.
    @ObservationIgnored private var dialogDepth = 0
    var dialogOpen: Bool { dialogDepth > 0 }
    /// Writing Tools is rewriting the draft in a panel of its own, which a click or the pointer leaving must not dismiss from under it.
    @ObservationIgnored var writingToolsActive = false
    func dialogChanged(_ shown: Bool) { dialogDepth = max(0, dialogDepth + (shown ? 1 : -1)) }
    /// Another display's panel is open, so a floating pill here would double the one in that panel.
    var otherPanelOpen = false
    /// Rick is saying something aloud. The speech output sets it through `NotchScreenManager.isSpeaking`.
    var isSpeaking = false
    /// The loudness of that speech, 0...1, read every frame by the speaking mark. Not observed, so reading it never redraws the pill.
    @ObservationIgnored var speechLevel: () -> Float = { 0 }
    /// The panel's Esc, for keys the SwiftUI tree never receives: the Settings tab, or a text editor that keeps Esc for itself.
    @ObservationIgnored var escape: () -> Void = {}
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var openedAt: Date?
    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var transition = 0

    init(screen: NSScreen) {
        isExternalDisplay = CGDisplayIsBuiltin(screen.rickDisplayID) == 0
        displayID = screen.rickDisplayID
        screenFrame = screen.frame
        visibleFrame = screen.visibleFrame
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        closedNotchSize = Self.closedSize(for: screen)
    }
    private static let homeMinWidth: CGFloat = 480
    private func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat { min(max(value, lower), upper) }
    /// Tallest Home panel: what the display leaves below the menu bar, less the tray under the panel, the open `@` list and the shadow margin.
    var homeMaxHeight: CGFloat {
        let list = mentionOpen ? NotchMetrics.mentionMaxHeight + RickSpacing.xs : 0
        return HomePanelHeight.maximum(visibleHeight: visibleFrame.height, reserve: NotchMetrics.trayGap + trayHeight + list + NotchMetrics.shadowPadding)
    }
    func setMentionOpen(_ open: Bool) {
        guard open != mentionOpen else { return }
        animateResting { mentionOpen = open }
        if !open { positionWindow() } // closing grows the canvas now; opening shrinks it once the panel settles
    }
    /// Widest Home panel: 40% of the display, the share the other tabs take, and never narrower than the minimum.
    var homeMaxWidth: CGFloat { max(Self.homeMinWidth, screenFrame.width * 0.4) }
    func setHomeHistoryExtra(_ extra: CGFloat) {
        guard extra != homeHistoryExtra else { return }
        animateResting { homeHistoryExtra = extra }
    }
    /// The Chats tab's top bar and the gap under it, which the live chat's height adds to what its transcript wants.
    static var chatsBarReserve: CGFloat { RickSize.iconAction + RickSpacing.sm }
    /// `chats` overrides the Chats tab's current mode, for a closed notch whose drop is sized from the live chat.
    func openContentSize(for tab: Tab, chats: ChatsMode? = nil) -> CGSize {
        if isOnboarding { return onboardingSize }
        let w = screenFrame.width, h = screenFrame.height
        switch tab {
        case .chats where (chats ?? chatsMode) == .live:
            let height = HomePanelHeight.fit(content: (homeBodyHeight ?? 190) + homeHistoryExtra + Self.chatsBarReserve + closedNotchSize.height + 24,
                                             floor: closedNotchSize.height + 2 * NotchMetrics.cornerOpen.bottom, maximum: homeMaxHeight)
            let width = clamp((homeBodyWidth ?? 0) + 2 * NotchMetrics.bodyInset, Self.homeMinWidth, homeMaxWidth)
            return CGSize(width: width, height: height)
        case .chats: return CGSize(width: clamp(w * 0.4, 540, 680), height: min(clamp(h * 0.42, 300, 480), homeMaxHeight))
        case .routines: return CGSize(width: clamp(w * 0.4, 560, 700), height: clamp(h * 0.48, 380, 560))
        case .connections: return CGSize(width: clamp(w * 0.4, 560, 700), height: clamp(h * 0.48, 380, 560))
        case .settings: return CGSize(width: clamp(w * 0.4, 560, 700), height: clamp(h * 0.48, 380, 560))
        }
    }
    var currentOpenContentSize: CGSize { openContentSize(for: selectedTab) }
    var restingSize: CGSize { isCompactResting ? NotchVisibilityPolicy.compactHandleSize : closedNotchSize }
    func setCompactResting(_ compact: Bool) {
        let compact = compact && isExternalDisplay && !hasPhysicalNotch
        guard isCompactResting != compact else { return }
        cancelHoverTasks()
        animateResting { isCompactResting = compact }
    }
    var trayHeight: CGFloat { measuredTrayHeight ?? NotchMetrics.trayHeight }
    /// Only grows, so the fixed canvas never shrinks under a tray that was already shown.
    func noteTrayHeight(_ height: CGFloat) {
        guard height > trayHeight else { return }
        measuredTrayHeight = height
        positionWindow()
    }
    var windowSize: CGSize {
        // Keep the original fixed animation canvas in normal mode. Resize the
        // native panel only for the external-display fullscreen handle, and only once its shape has settled.
        if state == .closed && isCompactResting && !isTransitioning { return restingSize }
        var sizes = Tab.allCases.map { openContentSize(for: $0) }
        sizes.append(openContentSize(for: .chats, chats: chatsMode == .live ? ChatsMode.list : ChatsMode.live))
        let size = sizes.reduce(CGSize(width: homeMaxWidth, height: homeMaxHeight)) { result, next in
            CGSize(width: max(result.width, next.width), height: max(result.height, next.height))
        }
        let height = size.height + NotchMetrics.trayGap + trayHeight + NotchMetrics.shadowPadding
        // The attach sheet hangs from the [+] button's top into the space below the tray, so the canvas grows by its reach, though never past the display's visible bottom.
        let reach = NotchMetrics.attachSheetMaxHeight - NotchMetrics.composerButton
        // An even width keeps the window's origin on a whole point, which AppKit rounds, so the panel stays centered on the camera.
        return CGSize(width: (size.width / 2).rounded(.up) * 2 + NotchMetrics.shadowPadding * 2,
                      height: max(height, min(height + reach, screenFrame.maxY - visibleFrame.minY)))
    }
    /// What the canvas leaves for the sheet, for a composer `composerWidth` wide whose top edge is `composerTop` below the window's top.
    func attachRoom(composerTop: CGFloat, composerWidth: CGFloat) -> AttachRoom {
        let canvas = windowSize
        return AttachRoom(below: max(0, canvas.height - NotchMetrics.shadowPadding - composerTop),
                          beside: max(0, (canvas.width - composerWidth) / 2 - NotchMetrics.shadowPadding))
    }
    func visibleRect(open: Bool) -> CGRect {
        let size = open ? currentOpenContentSize : restingSize
        return CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.maxY - size.height, width: size.width, height: size.height)
    }
    var pointerOverClosedNotch: Bool { visibleRect(open: false).contains(NSEvent.mouseLocation) }
    /// While the notch rests closed, the lowest screen y a pointer move can matter at: the notch and the pill that drops under it. Nil when the whole canvas can answer: open or moving, or a card, sheet, list or dialog hangs lower.
    var restingReachBottom: CGFloat? {
        guard state == .closed, !isTransitioning, !showsCard, !attachCard.isMounted, !mentionOpen, !dialogOpen else { return nil }
        return visibleRect(open: false).minY - NotchMetrics.dropGap - trayHeight - NotchMetrics.shadowPadding
    }
    /// The composer's zone, and while the attach sheet is mounted, an approval card is up or the `@` list is open, everything under it down to the canvas: the sheet and its Add bubble, the card, or the list.
    func trayRect(open: Bool) -> CGRect {
        let body = visibleRect(open: open)
        let tray = CGRect(x: body.minX, y: body.minY - NotchMetrics.trayGap - trayHeight,
                          width: body.width, height: trayHeight)
        guard open, attachCard.isMounted || showsCard || mentionOpen else { return tray }
        let canvas = windowSize
        let bottom = screenFrame.maxY - canvas.height + NotchMetrics.shadowPadding
        return tray.union(CGRect(x: screenFrame.midX - canvas.width / 2 + NotchMetrics.shadowPadding, y: bottom,
                                 width: canvas.width - 2 * NotchMetrics.shadowPadding, height: tray.minY - bottom))
    }
    func attach(window: NSWindow) { self.window = window; attachCard.host = window; positionWindow() }
    func owns(_ other: NSWindow?) -> Bool { other != nil && other === window }
    func refresh(for screen: NSScreen) {
        isExternalDisplay = CGDisplayIsBuiltin(screen.rickDisplayID) == 0
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        if hasPhysicalNotch || !isExternalDisplay { isCompactResting = false }
        screenFrame = screen.frame; visibleFrame = screen.visibleFrame; closedNotchSize = Self.closedSize(for: screen); positionWindow()
    }
    private func positionWindow() {
        let size = windowSize
        let frame = CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.maxY - size.height,
                           width: size.width, height: size.height)
        guard let window, window.frame != frame else { return }
        window.setFrame(frame, display: true)
    }
    /// The model is not a view, so it reads Reduce Motion from the system when a transition starts.
    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private static var panelMotion: Animation { reduceMotion ? RickMotion.animation(.morph, reduceMotion: true) : RickMotion.panel }
    /// Grows the window now and shrinks it only after the shape settles, so the compact panel never clips its own
    /// animation. Any later open, close or compact change bumps `transition`, which voids this completion.
    /// SwiftUI calls the completion outside Swift concurrency, so it is `@Sendable` and hops instead of asserting main-actor isolation on entry.
    private func animateResting(using animation: Animation? = nil, _ change: () -> Void) {
        transition += 1
        let current = transition
        isTransitioning = true
        positionWindow()
        withAnimation(animation ?? Self.panelMotion, completionCriteria: .logicallyComplete, change) { @Sendable [weak self] in
            Task { @MainActor [weak self] in
                guard let self, transition == current else { return }
                isTransitioning = false
                positionWindow()
            }
        }
    }
    /// Home's wanted body size, rounded up to four device pixels so per-token growth retargets one spring instead of one per frame.
    func fitHomeBody(_ size: CGSize, scale: CGFloat) {
        let step = 4 / scale
        let height = (size.height / step).rounded(.up) * step, width = (size.width / step).rounded(.up) * step
        guard height != homeBodyHeight || width != homeBodyWidth else { return }
        withAnimation(Self.panelMotion) { homeBodyHeight = height; homeBodyWidth = width }
    }
    /// Chats lands on `landing`: the conversation for anything that asks to see it, the list for the person coming back to the tab. Leaving Chats leaves the list for the way back.
    func select(_ tab: Tab, landing: ChatsMode = .live) {
        if tab == .chats { chatsMode = landing } else if selectedTab == .chats { chatsMode = .list }
        guard selectedTab != tab else { return }
        tabForward = tab.index > selectedTab.index
        selectedTab = tab
    }
    /// Opens on the live chat unless a request names a tab. The tab is set while the panel is closed, so it never shows as a switch.
    /// Setup has no tabs, so a request for one just opens setup.
    func open(on tab: Tab? = nil, automatic: Bool = false, landing: ChatsMode = .live, peek: Bool = false) {
        let tab = isOnboarding ? nil : tab
        cancelHoverTasks()
        hoverSuppressed = false
        guard state != .open else {
            if let tab { select(tab, landing: landing) }
            if !automatic, isAutoOpened { engage(); onStateChange?() }
            return
        }
        writingToolsActive = false
        selectedTab = tab ?? .chats
        chatsMode = landing
        isAutoOpened = automatic || peek
        isPeeking = peek
        // Expand a compact native window before animating any SwiftUI geometry.
        // Open and close share the same completion tracking, including reversals.
        animateResting { state = .open }
        openedAt = .now; onStateChange?()
    }
    func engage() { (isAutoOpened, isPeeking) = (false, false) }
    func close(forSend: Bool = false) {
        cancelHoverTasks()
        guard state != .closed else { return }
        (isAutoOpened, isPeeking) = (false, false)
        writingToolsActive = false
        closedBySend = forSend
        hoverSuppressed = forSend
        attachCard.close()
        animateResting(using: RickMotion.animation(.dismiss, reduceMotion: Self.reduceMotion)) { state = .closed }
        openedAt = nil
        onStateChange?()
    }
    var canAutoClose: Bool { state == .open && !isOnboarding && !writingToolsActive && !attachCard.isPicking && Date.now.timeIntervalSince(openedAt ?? .now) > 0.6 }
    /// `peek` says, when the delay is over, whether the open is a peek at a busy notch; see `isPeeking`.
    func hoverEntered(delay: TimeInterval = 0.28, peek: @escaping @MainActor () -> Bool = { false }, isStillHovering: @escaping @MainActor () -> Bool) {
        guard state == .closed, !hoverSuppressed, isStillHovering() else { return }
        hoverTask?.cancel()
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, state == .closed, isStillHovering() else { return }
            open(peek: peek())
        }
    }
    func hoverExited(pointer: CGPoint = NSEvent.mouseLocation) {
        hoverTask?.cancel()
        releaseHover(pointer: pointer)
    }
    /// SwiftUI can miss the exit while the notch shrinks under the pointer, so the close checks again when it settles.
    func releaseHover(pointer: CGPoint = NSEvent.mouseLocation) {
        if !visibleRect(open: false).insetBy(dx: -8, dy: -8).contains(pointer) { hoverSuppressed = false }
    }
    func cancelHoverTasks() { hoverTask?.cancel() }
    deinit { hoverTask?.cancel() }
    private static func closedSize(for screen: NSScreen) -> CGSize {
        var width = NotchMetrics.fallbackClosedSize.width
        if let left = screen.auxiliaryTopLeftArea?.width, let right = screen.auxiliaryTopRightArea?.width {
            width = screen.frame.width - left - right + 4
        }
        let height = screen.safeAreaInsets.top > 0 ? screen.safeAreaInsets.top : max(30, screen.frame.maxY - screen.visibleFrame.maxY - 1)
        return CGSize(width: width, height: height)
    }
}
/// Home hugs its content between a floor and the display's limit.
enum HomePanelHeight {
    static func maximum(visibleHeight: CGFloat, reserve: CGFloat) -> CGFloat { max(0, visibleHeight - reserve) }

    /// The floor wins on a display too small for it, so the panel never collapses below its own corners.
    static func fit(content: CGFloat, floor: CGFloat, maximum: CGFloat) -> CGFloat { min(max(content, floor), max(maximum, floor)) }
}

extension NSScreen {
    var rickDisplayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

extension EnvironmentValues {
    /// The panel's model, so a dialog can hold it open.
    @Entry var notchHost: NotchViewModel?
}

private struct HoldsNotchOpen: ViewModifier {
    let isPresented: Bool
    @Environment(\.notchHost) private var host
    @State private var counted = false

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, shown in set(shown) }
            .onDisappear { set(false) }
    }

    private func set(_ shown: Bool) {
        guard shown != counted else { return }
        counted = shown
        host?.dialogChanged(shown)
    }
}

extension View {
    /// Keeps the notch panel from collapsing while `isPresented` is true. Apply beside every `.alert`, `.confirmationDialog`, `.sheet` and `.popover`.
    func holdsNotchOpen(_ isPresented: Bool) -> some View { modifier(HoldsNotchOpen(isPresented: isPresented)) }
}
