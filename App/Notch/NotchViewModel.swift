import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class NotchViewModel {
    enum State { case closed, open }
    enum Tab: String, CaseIterable, Identifiable {
        case home, history, settings
        var id: String { rawValue }
        var symbol: String {
            switch self { case .home: "message"; case .history: "clock.arrow.circlepath"; case .settings: "gearshape" }
        }
        var label: String {
            switch self { case .home: "Chat"; case .history: "History"; case .settings: "Settings" }
        }
    }
    private(set) var state: State = .closed
    var selectedTab = Tab.home
    private(set) var closedNotchSize: CGSize
    private(set) var screenFrame: CGRect
    private(set) var isCompactResting = false
    private(set) var isExternalDisplay: Bool
    private(set) var hasPhysicalNotch: Bool
    /// True from the first animated resting change until the shape settles; the window stays large meanwhile.
    private(set) var isTransitioning = false
    private(set) var measuredTrayHeight: CGFloat?
    var homeBodyHeight: CGFloat?
    /// Height added to Home while the user browses earlier messages; zero when following the latest.
    private(set) var homeHistoryExtra: CGFloat = 0
    var onStateChange: (() -> Void)?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var openedAt: Date?
    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var transition = 0

    init(screen: NSScreen) {
        isExternalDisplay = CGDisplayIsBuiltin(screen.rickDisplayID) == 0
        screenFrame = screen.frame
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        closedNotchSize = Self.closedSize(for: screen)
        homeBodyHeight = (UserDefaults.standard.object(forKey: "rick.homeBodyHeight") as? Double).map { CGFloat($0) }
    }
    private func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat { min(max(value, lower), upper) }
    var homeMaxHeight: CGFloat { screenFrame.height * 0.5 }
    func setHomeHistoryExtra(_ extra: CGFloat) {
        guard extra != homeHistoryExtra else { return }
        animateResting { homeHistoryExtra = extra }
    }
    func openContentSize(for tab: Tab) -> CGSize {
        let w = screenFrame.width, h = screenFrame.height
        switch tab {
        case .home:
            let height = clamp((homeBodyHeight ?? 190) + homeHistoryExtra + closedNotchSize.height + 24, 124, homeMaxHeight)
            return CGSize(width: clamp(w * 0.32, 480, 560), height: height)
        case .history: return CGSize(width: clamp(w * 0.4, 540, 680), height: clamp(h * 0.34, 240, 400))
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
        let size = Tab.allCases.reduce(CGSize(width: 0, height: homeMaxHeight)) { result, tab in
            let next = openContentSize(for: tab)
            return CGSize(width: max(result.width, next.width), height: max(result.height, next.height))
        }
        return CGSize(width: size.width + NotchMetrics.shadowPadding * 2,
                      height: size.height + NotchMetrics.trayGap + trayHeight + NotchMetrics.shadowPadding)
    }
    func visibleRect(open: Bool) -> CGRect {
        let size = open ? currentOpenContentSize : restingSize
        return CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.maxY - size.height, width: size.width, height: size.height)
    }
    func trayRect(open: Bool) -> CGRect {
        let body = visibleRect(open: open)
        return CGRect(x: body.minX, y: body.minY - NotchMetrics.trayGap - trayHeight,
                      width: body.width, height: trayHeight)
    }
    func attach(window: NSWindow) { self.window = window; positionWindow() }
    func refresh(for screen: NSScreen) {
        isExternalDisplay = CGDisplayIsBuiltin(screen.rickDisplayID) == 0
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        if hasPhysicalNotch || !isExternalDisplay { isCompactResting = false }
        screenFrame = screen.frame; closedNotchSize = Self.closedSize(for: screen); positionWindow()
    }
    private func positionWindow() {
        let size = windowSize
        let frame = CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.maxY - size.height,
                           width: size.width, height: size.height)
        guard let window, window.frame != frame else { return }
        window.setFrame(frame, display: true)
    }
    /// Grows the window now and shrinks it only after the shape settles, so the compact panel never clips its own
    /// animation. Any later open, close or compact change bumps `transition`, which voids this completion.
    /// SwiftUI calls the completion outside Swift concurrency, so it is `@Sendable` and hops instead of asserting main-actor isolation on entry.
    private func animateResting(_ change: () -> Void) {
        transition += 1
        let current = transition
        isTransitioning = true
        positionWindow()
        withAnimation(RickMotion.panel, completionCriteria: .logicallyComplete, change) { @Sendable [weak self] in
            Task { @MainActor [weak self] in
                guard let self, transition == current else { return }
                isTransitioning = false
                positionWindow()
            }
        }
    }
    func select(_ tab: Tab) {
        guard selectedTab != tab else { return }
        selectedTab = tab
    }
    /// Opens on Home unless a request names a tab. The tab is set while the panel is closed, so it never shows as a switch.
    func open(on tab: Tab? = nil) {
        cancelHoverTasks()
        guard state != .open else {
            if let tab { select(tab) }
            return
        }
        selectedTab = tab ?? .home
        // Expand a compact native window before animating any SwiftUI geometry.
        // Open and close share the same completion tracking, including reversals.
        animateResting { state = .open }
        openedAt = .now; onStateChange?()
    }
    func close() {
        cancelHoverTasks()
        guard state != .closed else { return }
        animateResting { state = .closed }
        openedAt = nil
        if let homeBodyHeight { UserDefaults.standard.set(Double(homeBodyHeight), forKey: "rick.homeBodyHeight") }
        onStateChange?()
    }
    var canAutoClose: Bool { state == .open && Date.now.timeIntervalSince(openedAt ?? .now) > 0.6 }
    func hoverEntered(delay: TimeInterval = 0.28, isStillHovering: @escaping @MainActor () -> Bool) {
        guard state == .closed, isStillHovering() else { return }
        hoverTask?.cancel()
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, state == .closed, isStillHovering() else { return }
            open()
        }
    }
    func hoverExited() { hoverTask?.cancel() }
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
extension NSScreen {
    var rickDisplayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
