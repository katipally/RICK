import AppKit
import Observation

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
    var selectedTab = Tab(rawValue: UserDefaults.standard.string(forKey: "rick.selectedTab") ?? "") ?? .home {
        didSet { UserDefaults.standard.set(selectedTab.rawValue, forKey: "rick.selectedTab") }
    }
    private(set) var closedNotchSize: CGSize
    private(set) var screenFrame: CGRect
    private(set) var isCompactResting = false
    private(set) var isExternalDisplay: Bool
    private(set) var hasPhysicalNotch: Bool
    let displayID: CGDirectDisplayID
    var homeBodyHeight: CGFloat?
    var onStateChange: (() -> Void)?
    var holdOpen = false { didSet { onStateChange?() } }
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var openedAt: Date?
    @ObservationIgnored private var hoverTask: Task<Void, Never>?

    init(screen: NSScreen) {
        displayID = screen.rickDisplayID
        isExternalDisplay = CGDisplayIsBuiltin(screen.rickDisplayID) == 0
        screenFrame = screen.frame
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        closedNotchSize = Self.closedSize(for: screen)
        homeBodyHeight = (UserDefaults.standard.object(forKey: "rick.homeBodyHeight") as? Double).map { CGFloat($0) }
    }
    private func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat { min(max(value, lower), upper) }
    func openContentSize(for tab: Tab) -> CGSize {
        let w = screenFrame.width, h = screenFrame.height
        switch tab {
        case .home:
            let height = clamp((homeBodyHeight ?? 190) + closedNotchSize.height + 24, 124, h * 0.5)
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
        isCompactResting = compact
        positionWindow()
    }
    var windowSize: CGSize {
        // Keep the original fixed animation canvas in normal mode. Resize the
        // native panel only for the external-display fullscreen handle.
        if state == .closed && isCompactResting { return restingSize }
        let size = Tab.allCases.reduce(CGSize(width: 0, height: screenFrame.height * 0.5)) { result, tab in
            let next = openContentSize(for: tab)
            return CGSize(width: max(result.width, next.width), height: max(result.height, next.height))
        }
        return CGSize(width: size.width + NotchMetrics.shadowPadding * 2,
                      height: size.height + NotchMetrics.trayReserve + NotchMetrics.shadowPadding)
    }
    func visibleRect(open: Bool) -> CGRect {
        let size = open ? currentOpenContentSize : restingSize
        return CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.maxY - size.height, width: size.width, height: size.height)
    }
    func trayRect(open: Bool) -> CGRect {
        let body = visibleRect(open: open)
        return CGRect(x: body.minX, y: body.minY - NotchMetrics.trayGap - NotchMetrics.trayHeight,
                      width: body.width, height: NotchMetrics.trayHeight)
    }
    func attach(window: NSWindow) { self.window = window; positionWindow() }
    func refresh(for screen: NSScreen) {
        isExternalDisplay = CGDisplayIsBuiltin(screen.rickDisplayID) == 0
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        if hasPhysicalNotch || !isExternalDisplay { isCompactResting = false }
        screenFrame = screen.frame; closedNotchSize = Self.closedSize(for: screen); positionWindow()
    }
    private func positionWindow() {
        let frame = CGRect(x: screenFrame.midX - windowSize.width / 2, y: screenFrame.maxY - windowSize.height,
                           width: windowSize.width, height: windowSize.height)
        guard let window, window.frame != frame else { return }
        window.setFrame(frame, display: true)
    }
    func open() {
        cancelHoverTasks()
        guard state != .open else { return }
        state = .open; openedAt = .now; positionWindow(); onStateChange?()
    }
    func close() {
        cancelHoverTasks()
        guard state != .closed else { return }
        state = .closed; openedAt = nil; positionWindow()
        if let homeBodyHeight { UserDefaults.standard.set(Double(homeBodyHeight), forKey: "rick.homeBodyHeight") }
        onStateChange?()
    }
    var canAutoClose: Bool { state == .open && !holdOpen && Date.now.timeIntervalSince(openedAt ?? .now) > 0.6 }
    func hoverEntered(delay: TimeInterval = 0.28) {
        guard state == .closed else { return }
        hoverTask?.cancel()
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.open()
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
