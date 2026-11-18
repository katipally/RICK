import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RHome

/// The field that was focused when a panel was drawn, held so Insert still reaches it after the focus has moved on.
struct BoardFocus: Sendable {
    let element: AXComputerElement
    let pid: pid_t
    let frame: CGRect?

    /// Seconds one read may wait on a stuck app; the board draws on the main actor.
    private static let readTimeout: Float = 0.5

    /// The focused element of the app the person was using. Rick's own panels are skipped, so a draw made while the notch is open
    /// still reads the app underneath. Nil without Accessibility access or when that app has no focused element.
    @MainActor static func capture() -> BoardFocus? {
        guard AXIsProcessTrusted(), let app = ScreenContextMonitor.shared.target(bundleID: ""),
              var root = SystemComputerBackend().root(pid: app.processIdentifier) as? AXElement else { return nil }
        AXUIElementSetMessagingTimeout(root.element, readTimeout)
        root.timeout = readTimeout
        guard let focused = (root.related(kAXFocusedUIElementAttribute) ?? markedField(in: root)) as? AXElement else { return nil }
        return BoardFocus(element: AXComputerElement(element: focused.element, timeout: readTimeout),
                          pid: app.processIdentifier, frame: focused.node().frame)
    }

    /// Whether the app's focused element is the captured one. Meant for after the app is active, when Electron answers the app-level read too.
    func stillFocused() -> Bool {
        guard var root = SystemComputerBackend().root(pid: pid) as? AXElement else { return false }
        AXUIElementSetMessagingTimeout(root.element, Self.readTimeout)
        root.timeout = Self.readTimeout
        guard let current = (root.related(kAXFocusedUIElementAttribute) ?? Self.markedField(in: root)) as? AXElement else { return false }
        return CFEqual(current.element, element.element)
    }

    private static let textRoles: Set<String> = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole]

    /// A Chromium or Electron app that is not active, such as Slack while Rick's notch has the focus, reports no focused element, yet its
    /// window still marks the field. Breadth-first from that window, bounded by `readTimeout` and a node count.
    private static func markedField(in app: AXElement) -> (any UIElementRef)? {
        guard let window = app.related(kAXFocusedWindowAttribute) ?? app.related(kAXMainWindowAttribute) else { return nil }
        var budget = WalkBudget(seconds: Double(readTimeout))
        var queue = [window], next = 0
        while next < queue.count, budget.spend() {
            let element = queue[next]
            next += 1
            let node = element.node()
            if node.focused, textRoles.contains(node.role) { return element }
            queue += element.children()
        }
        return nil
    }
}

/// What an Insert click came to. `unconfirmed` means the write was accepted but the field cannot be read back, so nothing more is sent.
enum BoardInsertOutcome: Sendable {
    case inserted, failed, unconfirmed

    var hint: String? {
        switch self {
        case .inserted: nil
        case .failed: "Could not insert. Use Copy."
        case .unconfirmed: "Inserted? If not, use Copy."
        }
    }
}

enum BoardInsert {
    @MainActor static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private enum Direct: Sendable { case wrote, refused, unavailable, unconfirmed }

    /// Read-backs after an AX write, spaced `settle` seconds apart: apps that apply the write asynchronously, such as Electron and web
    /// views, show it a moment later.
    private static let readBacks = 4
    private static let settle: TimeInterval = 0.05

    /// Writes `text` into the captured field. Accessibility first, which needs no focus change; if the field cannot be written, the app is
    /// brought forward and the text is pasted, but only once the captured field is verifiably the focused one. A field that accepted the
    /// write, or may still be applying it, is never pasted into as well.
    @MainActor static func perform(_ text: String, mode: BoardInsertMode, into focus: BoardFocus) async -> BoardInsertOutcome {
        guard !text.isEmpty else { return .failed }
        let direct: Direct
        do { direct = try await bounded(3) { write(text, mode: mode, into: focus.element) } ?? .unconfirmed } catch { direct = .refused }
        switch direct {
        case .wrote: return .inserted
        case .refused: return .failed
        case .unconfirmed: return .unconfirmed
        case .unavailable: return await paste(text, mode: mode, into: focus) ? .inserted : .failed
        }
    }

    /// Secure fields are never written, and neither is a field whose state could not be read, since it might be secure. Only a field that
    /// cannot take the write at all is `unavailable`; once the write is acknowledged or may still land, the answer is `wrote` or
    /// `unconfirmed`, so a slow app is not pasted into a second time.
    private static func write(_ text: String, mode: BoardInsertMode, into element: AXComputerElement) -> Direct {
        let node = element.node()
        guard !node.isSecure, node.role != "AXUnknown" else { return .refused }
        let attribute = mode == .replaceAll ? kAXValueAttribute : kAXSelectedTextAttribute
        guard element.isSettable(attribute) else { return .unavailable }
        let before = element.text(kAXValueAttribute)
        if mode == .insert { collapseSelection(of: element.element) }
        switch element.write(attribute, text: text) {
        case .done: break
        case .unreachable: return .unconfirmed
        default: return .unavailable
        }
        var after: String?
        for read in 0..<readBacks {
            if read > 0 { Thread.sleep(forTimeInterval: settle) }
            after = element.text(kAXValueAttribute)
            if let after, after.contains(text), mode == .replaceAll || after != before { return .wrote }
        }
        return after != nil && after != before ? .wrote : .unconfirmed
    }

    private static func selectedRange(of element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) else { return nil }
        return range
    }

    /// Moves the caret to the end of the selection, so writing the selected text adds to it instead of replacing it. A field that refuses
    /// the move keeps its selection and the write replaces it.
    private static func collapseSelection(of element: AXUIElement) {
        guard var range = selectedRange(of: element), range.length > 0 else { return }
        range = CFRange(location: range.location + range.length, length: 0)
        if let caret = AXValueCreate(.cfRange, &range) {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, caret)
        }
    }

    @MainActor private static func paste(_ text: String, mode: BoardInsertMode, into focus: BoardFocus) async -> Bool {
        guard AXIsProcessTrusted(), let app = NSRunningApplication(processIdentifier: focus.pid), !app.isTerminated else { return false }
        // The person pressed Insert, which is the consent to take their keyboard for this paste.
        guard (try? await RoutePolicy.gate({ .ask }, userInitiated: true)) != nil else { return false }
        ComputerTrace.focus("BoardInsert activate", target: focus.pid)
        app.activate()
        var front = false
        for _ in 0..<20 {
            front = NSWorkspace.shared.frontmostApplication?.processIdentifier == focus.pid
            if front { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard front else { return false }
        ComputerTrace.focus("BoardInsert AXFocused write", target: focus.pid)
        _ = try? await bounded(1) { focus.element.write(kAXFocusedAttribute, flag: true) }
        try? await Task.sleep(for: .milliseconds(60))
        guard (try? await bounded(1) { focus.stillFocused() }) == true else { return false }
        if mode == .replaceAll, !press("a") { return false }
        if mode == .insert, (try? await bounded(1) { (selectedRange(of: focus.element.element)?.length ?? 0) > 0 }) == true {
            _ = press("right", command: false)
            try? await Task.sleep(for: .milliseconds(30))
        }

        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
        board.clearContents()
        board.setString(text, forType: .string)
        // Clipboard managers skip transient entries, so the person's history does not collect the draft.
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let stamp = board.changeCount
        let sent = press("v")
        // The target reads the pasteboard after the key event returns, so restoring at once would paste the old contents.
        try? await Task.sleep(for: .milliseconds(500))
        if board.changeCount == stamp {
            board.clearContents()
            board.writeObjects(saved.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: type) }
                return item
            })
        }
        return sent
    }

    @MainActor private static func press(_ key: String, command: Bool = true) -> Bool {
        guard let code = LayoutKeys.code(for: key) ?? ComputerKeys.code(for: key), let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = command ? .maskCommand : []
            event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
            event.post(tap: .cgSessionEventTap)
        }
        return true
    }
}

/// Key codes for the characters of the keyboard layout in use, so Cmd+A and Cmd+V land on the right keys on Dvorak, AZERTY and the like.
/// The ASCII-capable layout is the one Cmd shortcuts follow when the current layout is not Latin. Read from the main actor only.
@MainActor private enum LayoutKeys {
    private static var cached: (layout: String, codes: [String: CGKeyCode])?

    static func code(for key: String) -> CGKeyCode? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let idPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
              let dataPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let id = Unmanaged<CFString>.fromOpaque(idPointer).takeUnretainedValue() as String
        if cached?.layout != id {
            // The layout data belongs to the input source, which nothing else here keeps alive.
            withExtendedLifetime(source) {
                cached = (id, codes(in: Unmanaged<CFData>.fromOpaque(dataPointer).takeUnretainedValue()))
            }
        }
        return cached?.codes[key]
    }

    /// O(128): the first key code that types each character, with no modifiers held.
    private static func codes(in data: CFData) -> [String: CGKeyCode] {
        let layout = UnsafeRawPointer(CFDataGetBytePtr(data)).assumingMemoryBound(to: UCKeyboardLayout.self)
        var codes: [String: CGKeyCode] = [:]
        for code in 0..<CGKeyCode(128) {
            var dead: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                 &dead, characters.count, &length, &characters) == noErr, length == 1 else { continue }
            let character = String(utf16CodeUnits: characters, count: length)
            if codes[character] == nil { codes[character] = code }
        }
        return codes
    }
}
