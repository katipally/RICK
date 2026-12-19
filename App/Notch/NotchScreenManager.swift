import AppKit
import SwiftUI

/// Owns one panel per display. A display without a camera notch rests as the compact handle when it has no menu bar strip or shows fullscreen content;
/// physical notches and explicitly opened panels remain available. The Show on setting orders out the panels of the displays it leaves out.
@MainActor
final class NotchScreenManager {
    private struct Panel {
        let window: NotchWindow
        let vm: NotchViewModel
    }

    private var panels: [CGDirectDisplayID: Panel] = [:]
    private var screenObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var menuBarObserver: NSObjectProtocol?
    private var lockObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var settingsTask: Task<Void, Never>?
    /// The display that last held the front app's window, kept while Rick itself is in front so opening the notch never moves it.
    private var activeDisplay: CGDirectDisplayID?
    private var presentationObserver: NSKeyValueObservation?
    private var visibilityTask: Task<Void, Never>?
    private var fullscreenPresentation = false
    private var rebuildTask: Task<Void, Never>?
    private var mouseMonitors: [Any] = []
    /// Per-panel timestamp of when the pointer first left its close zone; reset
    /// to nil whenever the pointer is back inside (or while aiming toward it).
    /// Drives the grace dwell.
    private var outsideSince: [CGDirectDisplayID: Date] = [:]
    /// Previous pointer sample per panel, so we can tell whether the pointer is
    /// moving TOWARD the panel (intent) versus drifting away.
    private var lastPointer: [CGDirectDisplayID: CGPoint] = [:]
    /// Panels whose pointer has been inside the close zone since they opened. A panel opened without the pointer (menu, link, Shortcuts) stays until it has.
    private var pointerEntered: Set<CGDirectDisplayID> = []
    /// Fires a delayed pointerMoved so a stationary-while-outside pointer still
    /// triggers the close. One pending task at a time.
    private var outsideRecheckTask: Task<Void, Never>?
    /// Follows a press outside the panel until its release, so a press that becomes a file drag is not taken for a click.
    private var pressTask: Task<Void, Never>?

    /// How long the pointer may stay off an idle panel before it closes.
    private static let outsideGrace: TimeInterval = 1.5
    /// A notch Rick opened on its own and nobody touched stays longer, since the answer is being read, until the reply is over.
    private static let autoCollapseGrace: TimeInterval = 5
    private static let pressPoll: Duration = .milliseconds(50)

    private var core: RickCore?
    private var chat: ChatStore?
    private var voice: VoiceController?
    private var pushToTalk: PushToTalkMonitor?
    private var autoOpen = NotchAutoOpen()
    /// Where the speech output connects: set `isSpeaking` when speech starts or ends, and `speechLevel` to read its smoothed loudness (0...1). Every display's notch follows.
    var isSpeaking = false { didSet { for panel in panels.values { panel.vm.isSpeaking = isSpeaking } } }
    var speechLevel: () -> Float = { 0 } { didSet { for panel in panels.values { panel.vm.speechLevel = speechLevel } } }

    /// Lock-free-enough throttle usable from the monitor callback thread.
    private final class PointerThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date.distantPast
        func shouldFire() -> Bool {
            lock.withLock {
                guard Date.now.timeIntervalSince(last) > 0.08 else { return false }
                last = .now
                return true
            }
        }
    }

    /// System agents that present permission/auth dialogs. While one of these is
    /// frontmost, panels drop below dialog level so the prompt is never hidden
    /// behind the notch.
    /// Lowercased so the membership check can't be broken by a casing typo (it
    /// was: the accessibility prompt's agent is `com.apple.universalaccessAuthWarn`,
    /// which never matched the miswritten id and so was hidden behind the notch).
    private nonisolated static let systemDialogAgents: Set<String> = [
        "com.apple.usernotificationcenter",   // TCC permission alerts
        "com.apple.securityagent",            // keychain / authorization
        "com.apple.coreservices.uiagent",     // gatekeeper & consent prompts
        "com.apple.corelocationagent",
        "com.apple.universalaccessauthwarn",  // "control this computer" accessibility prompt
    ]

    func start(core: RickCore, chat: ChatStore, voice: VoiceController, pushToTalk: PushToTalkMonitor) {
        self.core = core
        self.chat = chat
        self.voice = voice
        self.pushToTalk = pushToTalk
        chat.onOpenRequest = { [weak self] run in self?.requestOpen(run: run) }
        rebuild()
        releaseKeyboardWhenWorking()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleRebuild() }
        }

        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            let yields = bundleID.map { Self.systemDialogAgents.contains($0.lowercased()) } ?? false
            Task { @MainActor in
                guard let self else { return }
                for (_, panel) in self.panels {
                    panel.window.yieldsToAgent = yields
                }
                self.refreshNotchVisibility()
            }
        }

        // A Space or fullscreen change can report the old visible frame for a moment, so the geometry is read again once it settles.
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshNotchVisibility(); self?.scheduleRebuild() }
        }
        // Undocumented, posted when "Automatically hide and show the menu bar" changes; the screen parameters notification may not follow.
        menuBarObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceMenuBarHidingChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleRebuild() }
        }
        // An open panel would otherwise still show the chat over the lock screen or a sleeping display.
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.closeAll() }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.closeAll() }
        }
        SummonShortcut.shared.action = { [weak self] in self?.summon() }
        SummonShortcut.shared.apply(core.settingsFile.value.summonShortcut)
        settingsTask = Task { [weak self] in
            for await _ in core.settingsFile.changes() {
                self?.refreshNotchVisibility()
                SummonShortcut.shared.apply(core.settingsFile.value.summonShortcut)
            }
        }
        presentationObserver = NSApp.observe(\.currentSystemPresentationOptions) { [weak self] _, _ in
            Task { @MainActor in self?.refreshNotchVisibility() }
        }

        // Mouse tracking is needed only while expanded. Virtual-notch visibility
        // has its own geometry check. Compact handles use their actual tiny window bounds.
    }

    /// Each time Rick starts working in an app, a panel that holds the keyboard lets go of it, so the app keeps key.
    private func releaseKeyboardWhenWorking() {
        withObservationTracking { _ = core?.computerUse.app } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.core?.computerUse.app != nil { for panel in self.panels.values { panel.window.releaseKeyboardForWork() } }
                self.releaseKeyboardWhenWorking()
            }
        }
    }

    /// The pointer monitors drive ONE thing, auto-close, which only matters
    /// while a panel is open. Hover-to-open is handled by SwiftUI, so closed =
    /// no mouse tracking. Installed on the first open, removed
    /// when the last panel closes (via each view-model's onStateChange).
    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        // SwiftUI onHover can miss exit events during animated resizes, so the
        // real pointer position is the authoritative close signal. Throttle
        // before the actor hop: this fires for every pointer move on screen.
        let throttle = PointerThrottle()
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { @Sendable [weak self] _ in
            guard throttle.shouldFire() else { return }
            Task { @MainActor in self?.pointerMoved() }
        }) {
            mouseMonitors.append(global)
        }
        // No mouseMoved arrives while a button is held, so a press that starts inside and is released outside would leave the pointer unobserved: the release starts the grace.
        if let releases = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp], handler: { @Sendable [weak self] _ in
            Task { @MainActor in self?.pointerMoved() }
        }) {
            mouseMonitors.append(releases)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseUp, .rightMouseUp], handler: { @Sendable [weak self] event in
            // Moves over a panel are as frequent as moves elsewhere, so they share the throttle; a release is rare and always counts.
            guard event.type != .mouseMoved || throttle.shouldFire() else { return event }
            // Hop off the handler stack: closing the last panel removes these
            // monitors synchronously, and removing a monitor from inside its own
            // handler is unsafe.
            Task { @MainActor in self?.pointerMoved() }
            return event
        }) {
            mouseMonitors.append(local)
        }
        // Click-away dismiss: a click landing in another app / the desktop
        // arrives as a GLOBAL mouseDown (clicks inside the panel are local and
        // never reach this). Closes the panel as soon as the click is released,
        // the deliberate counterpart to the mouse-leave grace.
        if let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { @Sendable [weak self] _ in
            Task { @MainActor in self?.pointerPressedOutside() }
        }) {
            mouseMonitors.append(clicks)
        }
        // Clicking or scrolling inside a panel Rick opened makes it the user's: it takes the keyboard and stays.
        // Local monitors run on the main thread before the click is delivered, so the first click already lands in a key window.
        if let touches = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel], handler: { @Sendable [weak self] event in
            let window = event.window
            MainActor.assumeIsolated { self?.panelTouched(window) }
            return event
        }) {
            mouseMonitors.append(touches)
        }
    }

    private func panelTouched(_ window: NSWindow?) {
        guard let panel = panels.values.first(where: { $0.window === window }), panel.vm.isAutoOpened else { return }
        engage(panel)
    }

    private func engage(_ panel: Panel) {
        panel.vm.engage()
        panel.window.keyboardCaptureAllowed = true
    }

    /// A press that ends without a file drag is a click. Picking up a file in Finder starts a drag session, which rewrites the drag pasteboard, and leaves the panel open as a drop target.
    private func pointerPressedOutside() {
        pressTask?.cancel()
        let pasteboard = NSPasteboard(name: .drag)
        let before = pasteboard.changeCount
        pressTask = Task { [weak self] in
            var dragged = false
            while NSEvent.pressedMouseButtons != 0 {
                guard (try? await Task.sleep(for: Self.pressPoll)) != nil else { return }
                dragged = dragged || pasteboard.changeCount != before
            }
            if !dragged { self?.pointerClickedOutside() }
        }
    }

    /// A click outside every open panel's zone dismisses it now (respecting the
    /// same guards as the hover close, never mid-response or mid-approval).
    private func pointerClickedOutside() {
        let pointer = NSEvent.mouseLocation
        for (id, panel) in panels where panel.vm.state == .open {
            // Tighter than the hover zone: a deliberate click just needs to be
            // clearly off the panel, not the generous "still aiming" margin.
            let zone = panel.vm.visibleRect(open: true)
                .union(panel.vm.trayRect(open: true))
                .insetBy(dx: -NotchMetrics.Panel.clickZoneInset, dy: -NotchMetrics.Panel.clickZoneInset)
            guard !zone.contains(pointer), canAutoClose(panel, deliberate: true) else { continue }
            outsideSince[id] = nil
            panel.vm.close()
        }
    }

    private func removeMouseMonitors() {
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        mouseMonitors.removeAll()
        outsideRecheckTask?.cancel()
        pressTask?.cancel()
        outsideSince.removeAll()
        lastPointer.removeAll()
        pointerEntered.removeAll()
    }

    /// Keep the monitors installed exactly while at least one panel is open, and
    /// hand the keyboard to whichever panel is open (composer typing), releasing
    /// it back to the user's app when all panels close.
    private func updateMouseMonitors() {
        if panels.values.contains(where: { $0.vm.state == .open }) {
            installMouseMonitors()
        } else {
            removeMouseMonitors()
        }
        for (id, panel) in panels {
            if panel.vm.state != .open { pointerEntered.remove(id) } else if Self.closeZone(panel.vm).contains(NSEvent.mouseLocation) { pointerEntered.insert(id) }
            panel.window.keyboardCaptureAllowed = panel.vm.state == .open && !panel.vm.isAutoOpened
            panel.vm.otherPanelOpen = panels.values.contains { $0.vm !== panel.vm && $0.vm.state == .open }
        }
    }

    func openChat() {
        preferredPanel?.vm.open(on: .chats)
    }

    /// The summon shortcut: closes a panel that is open and holds the keyboard, gives the keyboard to one that is open without it, and otherwise opens the chat to type.
    func summon() {
        guard let open = panels.values.first(where: { $0.vm.state == .open && $0.window.isVisible }) else { return openChat() }
        if open.window.isKeyWindow, NSApp.isActive { return open.vm.close() }
        open.vm.open(on: .chats)
        open.window.takeKeyboard()
    }

    func openSettings() {
        preferredPanel?.vm.open(on: .settings)
    }

    /// The panel a menu command acts on: one that is open, else the one `preferredPanel` picks.
    private var commandPanel: Panel? { panels.values.first { $0.vm.state == .open } ?? preferredPanel }

    func show(_ tab: NotchViewModel.Tab) { commandPanel?.vm.open(on: tab, landing: .list) }

    func newSideChat() {
        guard let vm = commandPanel?.vm else { return }
        vm.open(on: .chats, landing: .list)
        vm.newSideChat()
    }

    func findChats() {
        guard let vm = commandPanel?.vm else { return }
        vm.open(on: .chats, landing: .list)
        vm.findChats()
    }

    func closeNotch() { commandPanel?.vm.close() }

    private func closeAll() {
        for panel in panels.values where panel.vm.state == .open { panel.vm.close() }
    }

    func openOnboarding() {
        preferredPanel?.vm.beginOnboarding()
    }

    var isNotchOpen: Bool { panels.values.contains { $0.vm.state == .open } }

    /// A notch is open on Chats, which shows approvals, questions and the task strip, or on Activity.
    var isShowingTasks: Bool { panels.values.contains { $0.vm.state == .open && ($0.vm.selectedTab == .chats || $0.vm.selectedTab == .activity) } }

    /// No notch is open or can float a pill (none is shown), so an offer needs a notification to be seen. A compact handle floats pills too.
    var needsBanner: Bool { !isNotchOpen && panels.values.allSatisfy { !$0.window.isVisible } }

    func openTask(_ id: String) {
        guard let vm = preferredPanel?.vm else { return }
        vm.open(on: .activity)
        if !vm.isOnboarding { vm.taskFocus = id }
    }

    func openActivity() {
        guard let vm = preferredPanel?.vm else { return }
        vm.open(on: .activity)
        if !vm.isOnboarding { vm.activityRequested = true }
    }

    func openMemory() {
        guard let vm = preferredPanel?.vm else { return }
        vm.open(on: .activity)
        if !vm.isOnboarding { vm.memoryRequested = true }
    }

    /// Opens the notch under the pointer for an answer, without activating Rick or taking the keyboard.
    private func requestOpen(run: Int) {
        guard let panel = preferredPanel else { return }
        let listening = voice.map { $0.isActive && $0.displayID == panel.vm.displayID } ?? false
        guard autoOpen.shouldOpen(run: run, isOpen: panel.vm.state == .open, enabled: chat?.answerOpensNotch ?? false,
                                  isCompactHandle: panel.vm.isCompactResting, isListening: listening) else { return }
        panel.vm.open(on: .chats, automatic: true)
        // Starts the close watch; the pointer may never move.
        pointerMoved()
    }

    func stop() {
        settingsTask?.cancel()
        SummonShortcut.shared.apply(nil)
        if let menuBarObserver { DistributedNotificationCenter.default().removeObserver(menuBarObserver) }
        if let lockObserver { DistributedNotificationCenter.default().removeObserver(lockObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        presentationObserver?.invalidate()
        presentationObserver = nil
        visibilityTask?.cancel()
        visibilityTask = nil
        rebuildTask?.cancel()
        outsideRecheckTask?.cancel()
        pressTask?.cancel()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        for monitor in mouseMonitors {
            NSEvent.removeMonitor(monitor)
        }
        mouseMonitors.removeAll()
        for (_, panel) in panels {
            panel.vm.cancelHoverTasks()
            panel.window.orderOut(nil)
        }
    }

    /// Display hot-plug/sleep fires bursts of change notifications; settle first.
    private func scheduleRebuild() {
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(RickTiming.rebuildDebounce))
            guard !Task.isCancelled else { return }
            self?.rebuild()
        }
    }

    private func rebuild() {
        var seen: Set<CGDirectDisplayID> = []

        for screen in NSScreen.screens {
            let id = screen.rickDisplayID
            seen.insert(id)
            if let panel = panels[id] {
                panel.vm.refresh(for: screen)
            } else {
                panels[id] = makePanel(for: screen)
            }
        }

        for (id, panel) in panels where !seen.contains(id) {
            panels.removeValue(forKey: id)
            hide(panel, id: id)
        }
        // A panel that went away may have been the only open one, and a new display needs to know about one that is.
        updateMouseMonitors()
        updateVisibilityMonitoring()
        refreshNotchVisibility()
    }

    private func makePanel(for screen: NSScreen) -> Panel {
        let vm = NotchViewModel(screen: screen)
        vm.isSpeaking = isSpeaking
        vm.speechLevel = speechLevel
        let window = NotchWindow(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow],
            backing: .buffered,
            defer: false
        )
        window.onEscape = { [weak vm] in vm?.escape() }
        window.yieldsKeyboard = { [weak self] in self?.core?.computerUse.app != nil }
        let root = NotchView(vm: vm, core: core, chat: chat, voice: voice, pushToTalk: pushToTalk)
        let hosting = NotchHostingView(rootView: root)
        // The view model owns the window frame; SwiftUI min/max sizes would clamp setFrame to the previous render.
        hosting.sizingOptions = []
        window.contentView = hosting
        vm.attach(window: window)
        window.reachBottom = { [weak vm] in vm?.restingReachBottom }
        vm.onStateChange = { [weak self, weak vm] in
            self?.updateMouseMonitors()
            self?.refreshNotchVisibility()
            if vm?.state == .open { self?.core?.prewarmSession { await vm?.settledOpen() ?? false }; self?.core?.warmForTurn() }
            else if let self, let vm { autoOpen.noteClosed(run: chat?.runID ?? 0, bySend: vm.closedBySend) }
        }
        return Panel(window: window, vm: vm)
    }

    /// Takes a panel off its display. Setup moves to a display that still shows a notch, at its step.
    private func hide(_ panel: Panel, id: CGDirectDisplayID) {
        panel.vm.cancelHoverTasks()
        panel.window.orderOut(nil)
        panel.vm.close()
        outsideSince.removeValue(forKey: id)
        if panel.vm.isOnboarding, let target = preferredPanel?.vm, target !== panel.vm, !target.isOnboarding {
            let step = panel.vm.onboardingStep
            target.beginOnboarding()
            target.onboardingStep = step
        }
        // Dictation shown only on that display would otherwise keep the microphone on unseen.
        if voice?.displayID == id { voice?.cancel() }
    }

    /// Menu actions open Rick on the display where the user invoked them, among the displays that show a notch.
    private var preferredPanel: Panel? {
        let pointer = NSEvent.mouseLocation
        let shown = panels.filter { $0.value.window.isVisible }
        return shown.values.first { $0.vm.screenFrame.contains(pointer) }
            ?? shown[CGMainDisplayID()] ?? shown.values.first ?? panels.values.first
    }

    private func updateVisibilityMonitoring() {
        guard fullscreenPresentation, panels.values.contains(where: { !$0.vm.hasPhysicalNotch }) else {
            visibilityTask?.cancel()
            visibilityTask = nil
            return
        }
        guard visibilityTask == nil else { return }
        // Entering or leaving fullscreen is announced by the presentation, space and activation observers, and a missing strip by the screen and
        // menu bar ones, so the poll runs only while fullscreen, for a window that moves or resizes within it.
        visibilityTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.refreshNotchVisibility()
            }
        }
    }

    private func refreshNotchVisibility() {
        let fullscreen = NSApp.currentSystemPresentationOptions.contains(.fullScreen)
        fullscreenPresentation = fullscreen
        updateVisibilityMonitoring()
        let choice = core?.settingsFile.value.notchDisplays ?? .all
        let needsSnapshot = choice == .active || fullscreen && panels.values.contains { !$0.vm.hasPhysicalNotch }
        // Read geometry only. No window names, image capture, Accessibility
        // control, or Screen Recording permission is needed for these fields.
        let snapshot = needsSnapshot
            ? CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            : []
        let windows = snapshot?.compactMap { item -> NotchVisibilityPolicy.Window? in
            guard let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  let layer = item[kCGWindowLayer as String] as? Int,
                  let pid = item[kCGWindowOwnerPID as String] as? Int32 else { return nil }
            return .init(bounds: frame, layer: layer, ownerPID: pid,
                         alpha: item[kCGWindowAlpha as String] as? Double ?? 1)
        } ?? []
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let ownPID = ProcessInfo.processInfo.processIdentifier
        // The live geometry, since a Space, fullscreen or menu bar change moves the visible frame without changing the display.
        for screen in NSScreen.screens { panels[screen.rickDisplayID]?.vm.refresh(for: screen) }
        if choice == .active, let found = frontDisplay(in: windows, primaryTop: primaryTop, ownPID: ownPID) { activeDisplay = found }
        let notched = Set(panels.filter { $0.value.vm.hasPhysicalNotch }.keys)
        for (id, panel) in panels {
            let screenFrame = NotchVisibilityPolicy.quartzFrame(panel.vm.screenFrame,
                                                               primaryScreenTop: primaryTop)
            // Update even while expanded: leaving fullscreen must restore normal
            // resting geometry before the next close. Missing metadata keeps the
            // normal mode; overlap alone is never enough to select compact mode.
            let compact = NotchVisibilityPolicy.shouldCompact(hasPhysicalNotch: panel.vm.hasPhysicalNotch,
                                                              menuBarStrip: panel.vm.menuBarStrip,
                                                              hasFullscreenPresentation: fullscreen,
                                                              screenFrame: screenFrame, windows: windows,
                                                              ownPID: ownPID)
            panel.vm.setCompactResting(compact)
            // An open panel stays where the person is using it until it closes.
            let shows = panel.vm.state == .open || NotchVisibilityPolicy.shows(id, choice: choice, notched: notched, main: CGMainDisplayID(), active: activeDisplay)
            if shows, !panel.window.isVisible { panel.window.orderFrontRegardless() }
            else if !shows, panel.window.isVisible { hide(panel, id: id) }
        }
    }

    /// The display holding the front app's frontmost window, read from window bounds alone. Nil while Rick or no window is in front.
    private func frontDisplay(in windows: [NotchVisibilityPolicy.Window], primaryTop: CGFloat, ownPID: Int32) -> CGDirectDisplayID? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != ownPID,
              let front = windows.first(where: { $0.ownerPID == pid && $0.layer == 0 && $0.alpha > 0 }) else { return nil }
        let center = CGPoint(x: front.bounds.midX, y: front.bounds.midY)
        return panels.first { NotchVisibilityPolicy.quartzFrame($0.value.vm.screenFrame, primaryScreenTop: primaryTop).contains(center) }?.key
    }

    /// The single auto-close authority. The close zone is the SOLID region from
    /// the notch body's top down to the floating tray's bottom (body ∪ tray,
    /// generously inset), so moving onto the composer / Stop pill never reads as
    /// "left the panel".
    /// While the pointer is aiming toward that zone (intent), the grace dwell is
    /// held; only a clear move away starts it.
    private func pointerMoved() {
        let pointer = NSEvent.mouseLocation
        let now = Date.now
        var awaitingClose = false

        for (id, panel) in panels where panel.vm.state == .open {
            let zone = Self.closeZone(panel.vm)
            if panel.vm.isAutoOpened, !panel.vm.isPeeking, panel.vm.visibleRect(open: true).union(panel.vm.trayRect(open: true)).contains(pointer) {
                engage(panel)
            }
            if zone.contains(pointer) {
                outsideSince[id] = nil
                lastPointer[id] = pointer
                pointerEntered.insert(id)
                continue
            }
            guard pointerEntered.contains(id) || panel.vm.isAutoOpened else { continue }

            let prev = lastPointer[id] ?? pointer
            lastPointer[id] = pointer

            // Intent: still heading toward the panel → hold the close, but keep
            // re-checking since the pointer may stop.
            if Self.isAiming(toward: zone, from: prev, to: pointer) {
                outsideSince[id] = nil
                awaitingClose = true
                continue
            }

            let since = outsideSince[id] ?? now
            outsideSince[id] = since

            if now.timeIntervalSince(since) >= (panel.vm.isAutoOpened && !panel.vm.isPeeking ? Self.autoCollapseGrace : Self.outsideGrace), canAutoClose(panel) {
                outsideSince[id] = nil
                panel.vm.close()
            } else {
                // The reply, an approval or a draft still holds it, so the grace starts when they let go.
                if !canAutoClose(panel) { outsideSince[id] = nil }
                // Dwell not yet elapsed, or a guard is holding it open; the
                // pointer may now be stationary, so re-check on a timer.
                awaitingClose = true
            }
        }

        if awaitingClose {
            scheduleOutsideRecheck()
        } else {
            outsideRecheckTask?.cancel()
        }
    }

    /// The solid body∪tray region, generously inset so the body↔tray gap and
    /// small overshoots stay "inside".
    static func closeZone(_ vm: NotchViewModel) -> CGRect {
        let inset = NotchMetrics.Panel.closeZoneInset
        return vm.visibleRect(open: true).union(vm.trayRect(open: true)).insetBy(dx: -inset.width, dy: -inset.height)
    }

    /// Apple's "menu aim" intent, in velocity-cone form: the pointer counts as
    /// aiming when it moved closer to the zone since the last sample AND its
    /// movement points into the zone (within ~60° of straight-at-it). A
    /// stationary or receding pointer is not aiming, so the dwell can run.
    static func isAiming(toward zone: CGRect, from prev: CGPoint, to cur: CGPoint) -> Bool {
        func distance(_ p: CGPoint) -> CGFloat {
            let dx = max(zone.minX - p.x, 0, p.x - zone.maxX)
            let dy = max(zone.minY - p.y, 0, p.y - zone.maxY)
            return (dx * dx + dy * dy).squareRoot()
        }
        guard distance(cur) < distance(prev) - 0.5 else { return false }
        let move = CGVector(dx: cur.x - prev.x, dy: cur.y - prev.y)
        let toZone = CGVector(dx: zone.midX - prev.x, dy: zone.midY - prev.y)
        let moveMag = (move.dx * move.dx + move.dy * move.dy).squareRoot()
        let zoneMag = (toZone.dx * toZone.dx + toZone.dy * toZone.dy).squareRoot()
        guard moveMag > 0.5, zoneMag > 0.5 else { return false }
        let cosine = (move.dx * toZone.dx + move.dy * toZone.dy) / (moveMag * zoneMag)
        return cosine > 0.5
    }

    /// The pointer can stop moving while outside a panel; without a timed
    /// re-check the grace dwell (or a lifted guard) would never be observed.
    private func scheduleOutsideRecheck() {
        outsideRecheckTask?.cancel()
        outsideRecheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.25))
            guard !Task.isCancelled else { return }
            self?.pointerMoved()
        }
    }

    /// Pointer-tracking close is allowed only when the view-model's own grace
    /// (state / 0.6s-since-open) passes AND nothing here demands the
    /// panel stay up: an in-flight response, a pending approval, a draft or an
    /// open sheet, or a held mouse button (file drag / text selection in progress).
    private func canAutoClose(_ panel: Panel, deliberate: Bool = false) -> Bool {
        guard panel.vm.canAutoClose else { return false }
        guard NotchAutoOpen.mayCollapse(isAutoOpened: panel.vm.isAutoOpened, isResponding: chat?.phase == .responding, isSpeaking: isSpeaking,
                                        approvalPending: core?.approvals.current != nil || core?.backgroundTasks.activeQuestion != nil || chat?.isActing == true,
                                        pointerInside: Self.closeZone(panel.vm).contains(NSEvent.mouseLocation),
                                        hasDraft: chat?.hasDraft == true, isEditing: panel.vm.isEditingOverPanel,
                                        deliberate: deliberate, peek: panel.vm.isPeeking) else { return false }
        // Protects the HOVER path from closing mid-drag or mid-text-selection. A click-away
        // decides on release, so it skips this.
        if !deliberate, NSEvent.pressedMouseButtons != 0 { return false }
        return true
    }
}
