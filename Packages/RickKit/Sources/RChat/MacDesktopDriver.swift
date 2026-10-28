import AppKit
import ApplicationServices
import ScreenCaptureKit

struct DesktopKey: Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags

    static func parse(_ text: String) throws -> DesktopKey {
        let parts = text.uppercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let key = parts.last, !key.isEmpty else { throw ChatError.invalidRequest("A key or key chord is required.") }
        var flags: CGEventFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "CMD", "COMMAND": flags.insert(.maskCommand)
            case "CTRL", "CONTROL": flags.insert(.maskControl)
            case "ALT", "OPTION": flags.insert(.maskAlternate)
            case "SHIFT": flags.insert(.maskShift)
            default: throw ChatError.invalidRequest("Unsupported key modifier: \(modifier)")
            }
        }
        let keys: [String: CGKeyCode] = [
            "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9,
            "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
            "O": 31, "U": 32, "I": 34, "P": 35, "L": 37, "J": 38, "K": 40, "N": 45, "M": 46,
            "RETURN": 36, "ENTER": 36, "TAB": 48, "SPACE": 49, "DELETE": 51, "BACKSPACE": 51,
            "ESCAPE": 53, "ESC": 53, "HOME": 115, "PAGEUP": 116, "FORWARDDELETE": 117,
            "END": 119, "PAGEDOWN": 121, "LEFT": 123, "RIGHT": 124, "DOWN": 125, "UP": 126,
            "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98,
            "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111
        ]
        guard let code = keys[key] else { throw ChatError.invalidRequest("Unsupported key. Use typeText for literal text, or a named key/chord such as CMD+L, TAB, or RETURN.") }
        return DesktopKey(code: code, flags: flags)
    }

    /// A key-down/key-up pair that inserts `character` without touching the clipboard.
    static func unicodeEvents(_ character: Character) -> (CGEvent, CGEvent)? {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return nil }
        let units = Array(String(character).utf16)
        units.withUnsafeBufferPointer { buffer in
            if let address = buffer.baseAddress {
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: address)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: address)
            }
        }
        down.flags = []; up.flags = []
        return (down, up)
    }
}

@MainActor
final class MacDesktopDriver: DesktopDriving {
    nonisolated static let eventTag: Int64 = 0x5249434B
    private let overlay: DesktopOverlay
    private let stop: @MainActor @Sendable () -> Void
    private var finished = false
    private var interrupted = false
    private var inputMonitor: Any?
    private var localInputMonitor: Any?

    init(stop: @escaping @MainActor @Sendable () -> Void) {
        self.stop = stop
        overlay = DesktopOverlay(stop: stop)
    }

    func finish() {
        finished = true
        pauseForApproval()
    }

    func pauseForApproval() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        if let localInputMonitor { NSEvent.removeMonitor(localInputMonitor) }
        inputMonitor = nil
        localInputMonitor = nil
        overlay.hide()
    }

    private func check() throws {
        try Task.checkCancellation()
        guard !finished, !interrupted else { throw ChatError.invalidRequest("Desktop stopped after user input. Review the current state before continuing.") }
        guard AXIsProcessTrusted() else { throw ChatError.invalidRequest("Enable Rick in Privacy & Security → Accessibility.") }
    }

    private func content() async throws -> SCShareableContent {
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        guard CGPreflightScreenCaptureAccess() else {
            throw ChatError.invalidRequest("Enable Rick in Privacy & Security → Screen & System Audio Recording. Use Request Screen Recording in Rick Settings, then restart Rick if macOS requests it.")
        }
        return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    }

    func windows(bundleID: String) async throws -> [DesktopWindow] {
        let content = try await content()
        return content.windows.compactMap { window in
            guard let owner = window.owningApplication, owner.processID != ProcessInfo.processInfo.processIdentifier,
                  window.windowLayer == 0, window.frame.width > 40, window.frame.height > 40,
                  bundleID.isEmpty || owner.bundleIdentifier == bundleID else { return nil }
            return descriptor(window)
        }.sorted { $0.id < $1.id }
    }

    func launch(bundleID: String) async throws {
        try check()
        guard bundleID != Bundle.main.bundleIdentifier,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw ChatError.invalidRequest("No installed app found for this bundle ID, or Rick itself was selected.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        try check()
    }

    private func descriptor(_ window: SCWindow) -> DesktopWindow {
        DesktopWindow(id: Int(window.windowID), bundleID: window.owningApplication?.bundleIdentifier ?? "",
                      pid: window.owningApplication?.processID ?? 0, title: window.title ?? "", frame: window.frame)
    }

    func observe(_ window: DesktopWindow, fullDisplay: Bool = false, maxPixels: Int = .max) async throws -> DesktopObservation {
        try check()
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid || frontWindowID(pid: window.pid) != window.id {
            NSRunningApplication(processIdentifier: window.pid)?.activate()
            raise(window)
            try await Task.sleep(for: .milliseconds(200))
            try check()
        }
        let content = try await content()
        guard let current = content.windows.first(where: {
            Int($0.windowID) == window.id && $0.owningApplication?.processID == window.pid
                && $0.owningApplication?.bundleIdentifier == window.bundleID
        }), current.frame.width > 0, current.frame.height > 0 else {
            throw ChatError.invalidRequest("Window closed, minimized, or on another Space. Call windows again, or use the computer tool's open to bring the app forward.")
        }
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: current.frame.midX, y: current.frame.midY)) }),
              let owner = current.owningApplication else {
            throw ChatError.invalidRequest("Window is not on an available display. Move it fully onto one display and observe again.")
        }
        let config = SCStreamConfiguration()
        // Capture only this application's content on the display, including menus
        // and child windows. Other apps and Rick's overlays are excluded.
        var captureFrame = current.frame
        for child in content.windows where child.owningApplication?.processID == window.pid && child.isOnScreen {
            let part = child.frame.intersection(display.frame)
            if !part.isNull, part.width > 1, part.height > 1 { captureFrame = captureFrame.union(part) }
        }
        captureFrame = fullDisplay ? display.frame : captureFrame.insetBy(dx: -12, dy: -12).intersection(display.frame)
        config.sourceRect = CGRect(x: captureFrame.minX - display.frame.minX, y: captureFrame.minY - display.frame.minY,
                                   width: captureFrame.width, height: captureFrame.height)
        let filter = SCContentFilter(display: display, including: [owner], exceptingWindows: [])
        filter.includeMenuBar = true
        // Capture at the display's own density so OCR reads small text; the model gets a copy scaled to its budget.
        let density = CGFloat(filter.pointPixelScale)
        config.width = max(1, Int((captureFrame.width * density).rounded()))
        config.height = max(1, Int((captureFrame.height * density).rounded()))
        config.showsCursor = false
        config.ignoreShadowsDisplay = true
        config.includeChildWindows = true
        config.captureResolution = .best
        let native = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        overlay.show(app: NSRunningApplication(processIdentifier: window.pid)?.localizedName ?? window.bundleID)
        beginMonitoring()
        let area = captureFrame
        let elements = try await bounded(1.2) { () -> [DesktopElement] in
            var budget = WalkBudget(seconds: 0.8, maxNodes: 1500)
            return ElementSearch.screenElements(root: SystemComputerBackend().root(pid: window.pid), within: area, budget: &budget)
        } ?? []
        return DesktopObservation(window: descriptor(current), image: ImageBudget.downscale(native, maxPixels: maxPixels),
                                  captureFrame: captureFrame, ocrImage: native, elements: elements)
    }

    func perform(_ args: DesktopArguments, observation: DesktopObservation) async throws {
        try check()
        let window = observation.window
        guard let app = NSRunningApplication(processIdentifier: window.pid), app.bundleIdentifier == window.bundleID,
              !app.isTerminated else { throw ChatError.invalidRequest("The target app is no longer running.") }
        // Do not click against a screenshot whose window was moved or resized.
        let current = try await windows(bundleID: window.bundleID)
        guard current.contains(where: { $0.id == window.id && $0.pid == window.pid && $0.frame == window.frame }) else {
            throw ChatError.invalidRequest("Window moved, resized, or closed. Observe again before acting.")
        }
        try check()
        // Observe establishes focus. A later foreground change is a takeover,
        // never a reason to steal focus back before injecting input.
        try checkForeground(window)
        beginMonitoring()
        overlay.show(app: app.localizedName ?? window.bundleID)
        let coords = DesktopCoordinates(frame: observation.captureFrame, width: observation.image.width, height: observation.image.height)
        let point: CGPoint
        if [.move, .click, .doubleClick, .rightClick, .drag, .scroll].contains(args.operation)
            || (args.operation == .typeText && (args.x != 0 || args.y != 0)) {
            point = try coords.point(x: args.x, y: args.y)
            try hitTest(point, window: window)
            overlay.move(to: point)
        } else { point = CGPoint(x: window.frame.midX, y: window.frame.midY) }

        switch args.operation {
        case .move:
            try postMouse(.mouseMoved, point: point, button: .left, window: window)
        case .click, .doubleClick, .rightClick:
            let right = args.operation == .rightClick
            let button: CGMouseButton = right ? .right : .left
            for index in 1...(args.operation == .doubleClick ? 2 : 1) {
                try checkForeground(window)
                try hitTest(point, window: window)
                try postMouse(right ? .rightMouseDown : .leftMouseDown, point: point, button: button, clickCount: index, window: window)
                // Always release an injected button, even if the task is cancelled.
                postRelease(right ? .rightMouseUp : .leftMouseUp, point: point, button: button, clickCount: index)
            }
            overlay.pulse()
        case .drag:
            let end = try coords.point(x: args.endX, y: args.endY)
            var lastPoint = point
            try postMouse(.leftMouseDown, point: point, button: .left, window: window)
            defer { postRelease(.leftMouseUp, point: lastPoint, button: .left) }
            for step in 1...18 {
                try checkForeground(window)
                let fraction = CGFloat(step) / 18
                lastPoint = CGPoint(x: point.x + (end.x - point.x) * fraction, y: point.y + (end.y - point.y) * fraction)
                overlay.move(to: lastPoint)
                try postMouse(.leftMouseDragged, point: lastPoint, button: .left, window: window)
                try await Task.sleep(for: .milliseconds(16))
            }
        case .scroll:
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: Int32(-args.amount), wheel2: 0, wheel3: 0) else {
                throw ChatError.invalidRequest("Could not create scroll input.")
            }
            try postMouse(.mouseMoved, point: point, button: .left, window: window)
            event.location = point
            try post(event, window: window)
        case .typeText:
            if args.x != 0 || args.y != 0 {
                try postMouse(.leftMouseDown, point: point, button: .left, window: window)
                postRelease(.leftMouseUp, point: point, button: .left)
                try await Task.sleep(for: .milliseconds(70))
            }
            try rejectSecureFocus(window)
            // Unicode events avoid modifying the user's clipboard. Split on Characters
            // so emoji and surrogate pairs are never split across events.
            for character in args.text {
                try checkForeground(window)
                try rejectSecureFocus(window)
                guard let (down, up) = DesktopKey.unicodeEvents(character) else {
                    throw ChatError.invalidRequest("Could not create keyboard input.")
                }
                try post(down, window: window)
                release(up)
                try await Task.sleep(for: .milliseconds(2))
            }
        case .key:
            try rejectSecureFocus(window)
            let key = try DesktopKey.parse(args.text)
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: false) else {
                throw ChatError.invalidRequest("Could not create key input.")
            }
            down.flags = key.flags; up.flags = []
            try post(down, window: window)
            release(up)
        case .wait:
            try await Task.sleep(for: .milliseconds(args.amount))
        default: throw ChatError.invalidRequest("This operation does not dispatch desktop input.")
        }
        // Allow UI updates before the mandatory screenshot. Monitor user takeover
        // during this interval too; no next input is sent if the user takes over.
        try await Task.sleep(for: .milliseconds(200))
        try check()
    }

    private func post(_ event: CGEvent, window: DesktopWindow) throws {
        try checkForeground(window)
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event.post(tap: .cghidEventTap)
    }

    private func release(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event.post(tap: .cghidEventTap)
    }

    private func postMouse(_ type: CGEventType, point: CGPoint, button: CGMouseButton,
                           clickCount: Int = 1, window: DesktopWindow) throws {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            throw ChatError.invalidRequest("Could not create mouse input.")
        }
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        try post(event, window: window)
    }

    private func postRelease(_ type: CGEventType, point: CGPoint, button: CGMouseButton, clickCount: Int = 1) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        release(event)
    }

    private func checkForeground(_ window: DesktopWindow) throws {
        try check()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid else {
            throw ChatError.invalidRequest("Focus changed to another app. Desktop input stopped.")
        }
        guard frontWindowID(pid: window.pid) == window.id else {
            throw ChatError.invalidRequest("A different window or dialog is in front. List and observe windows again.")
        }
    }

    private func frontWindowID(pid: pid_t) -> Int? {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return list.first {
            ($0[kCGWindowOwnerPID as String] as? Int) == Int(pid)
                && ($0[kCGWindowLayer as String] as? Int) == 0
        }?[kCGWindowNumber as String] as? Int
    }

    private func hitTest(_ point: CGPoint, window: DesktopWindow) throws {
        guard !overlay.coversControl(point) else { throw ChatError.invalidRequest("Rick's Stop panel covers this point. Choose another point.") }
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let hit = list.first { item in
            guard (item[kCGWindowOwnerPID as String] as? Int) != Int(ProcessInfo.processInfo.processIdentifier),
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return frame.contains(point)
        }
        if (hit?[kCGWindowOwnerPID as String] as? Int) == Int(window.pid) { return }
        // App menu bars may be composited by WindowServer. Accessibility resolves
        // their actual owning app and prevents clicking an unrelated system menu.
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
           let element {
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, pid == window.pid { return }
        }
        throw ChatError.invalidRequest("The target point belongs to another app or is covered. Observe again.")
    }

    private func raise(_ window: DesktopWindow) {
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        for candidate in windows {
            var positionValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(candidate, kAXPositionAttribute as CFString, &positionValue) == .success,
                  AXUIElementCopyAttributeValue(candidate, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let positionValue, let sizeValue,
                  CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { continue }
            var position = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(unsafeDowncast(positionValue, to: AXValue.self), .cgPoint, &position)
            AXValueGetValue(unsafeDowncast(sizeValue, to: AXValue.self), .cgSize, &size)
            if abs(position.x - window.frame.minX) < 2 && abs(position.y - window.frame.minY) < 2
                && abs(size.width - window.frame.width) < 2 && abs(size.height - window.frame.height) < 2 {
                _ = AXUIElementPerformAction(candidate, kAXRaiseAction as CFString)
                return
            }
        }
    }

    private func rejectSecureFocus(_ window: DesktopWindow) throws {
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
            var subrole: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(unsafeDowncast(focused, to: AXUIElement.self), kAXSubroleAttribute as CFString, &subrole)
            if subrole as? String == kAXSecureTextFieldSubrole {
                throw ChatError.invalidRequest("Rick does not type into secure fields. Complete sign-in yourself, then continue.")
            }
        }
    }

    private func beginMonitoring() {
        guard inputMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]
        let takeover: @Sendable (NSEvent) -> Void = { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.eventTag else { return }
            // NSEvent monitors run on the main thread. Human input ends this driver,
            // including input received while the model thinks between tool calls.
            MainActor.assumeIsolated {
                self?.interrupted = true
                self?.overlay.hide()
                self?.stop()
            }
        }
        inputMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: takeover)
        localInputMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            takeover(event)
            return event
        }
    }
}
