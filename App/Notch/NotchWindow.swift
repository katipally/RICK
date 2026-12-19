import AppKit
import RHome
import SwiftUI

final class NotchWindow: NSPanel {
    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)

        isFloatingPanel = true
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = Self.normalLevel
        collectionBehavior = [
            .fullScreenAuxiliary,
            .canJoinAllApplications,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
    }

    /// Above the menu bar: the notch must cover the menu-bar strip.
    static let normalLevel: NSWindow.Level = .mainMenu + 3

    /// A system agent is showing a permission or auth prompt.
    var yieldsToAgent = false { didSet { updateLevel() } }
    /// An AppKit open or save panel of ours is up; see `NotchHold`.
    var yieldsToPanel = false { didSet { updateLevel() } }

    /// While either is up the notch drops below dialog level, so the dialog is never hidden behind it.
    private func updateLevel() { level = yieldsToAgent || yieldsToPanel ? .floating : Self.normalLevel }

    /// True while Rick works in another app: the panel then neither activates Rick nor takes the keyboard, so keys and the front stay with that app.
    var yieldsKeyboard: @MainActor () -> Bool = { false }

    /// The panel takes the keyboard only while it's expanded (see
    /// NotchScreenManager.updateKeyboardCapture): opening focuses the composer so
    /// you can type straight in; closing hands the keyboard back to your app.
    /// Hover never activates Rick. A programmatic makeKey() from an inactive agent app does not move the
    /// system keyboard focus, so a user-initiated open activates Rick and remembers the app to hand back to.
    var keyboardCaptureAllowed = false {
        didSet {
            guard oldValue != keyboardCaptureAllowed else { return }
            if keyboardCaptureAllowed {
                takeKeyboard()
            } else if isKeyWindow {
                // Give up key + first responder so the frontmost app's window
                // reclaims the keyboard (the notch stays on top at its level).
                makeFirstResponder(nil)
                resignKey()
            }
            if !keyboardCaptureAllowed { returnFocus() }
        }
    }
    private var previousApp: NSRunningApplication?

    /// Activates Rick, remembering the app to hand back to, and puts the keyboard in the composer. Also for a panel that already may capture but lost key, as when the summon shortcut reaches it.
    func takeKeyboard() {
        guard keyboardCaptureAllowed, !yieldsKeyboard() else { return }
        if !NSApp.isActive {
            previousApp = NSWorkspace.shared.frontmostApplication
            ComputerTrace.focus("NotchWindow open NSApp.activate")
            NSApp.activate()
        }
        makeKey()
        focusComposer()
    }

    /// The composer asks for focus while the panel can't yet become key, and never asks again.
    private func focusComposer() {
        guard !(firstResponder is NSTextView), let composer = contentView?.firstDescendant(ofType: ComposerNSTextView.self), composer.isEditable else { return }
        makeFirstResponder(composer)
    }

    var onEscape: () -> Void = {}

    /// A text view keeps Esc for itself (completion), so Esc here closes the panel unless it is composing marked text. The composer hands Esc up on its own.
    private func closesOnEscape(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty, keyboardCaptureAllowed else { return false }
        guard let text = firstResponder as? NSTextView else { return true }
        return !(text is ComposerNSTextView) && !text.hasMarkedText()
    }

    /// The lowest screen y where a pointer move can matter, or nil for the whole window. The window is a canvas for the open panel, and each move across its empty part would cost SwiftUI a hover pass.
    var reachBottom: @MainActor () -> CGFloat? = { nil }
    private var pointerReaches = true

    /// The first move out of reach still goes through, so SwiftUI sees the pointer leave.
    private func movesOutOfReach(_ event: NSEvent) -> Bool {
        guard event.type == .mouseMoved else { return false }
        let reaches = reachBottom().map { convertPoint(toScreen: event.locationInWindow).y >= $0 } ?? true
        defer { pointerReaches = reaches }
        return !reaches && !pointerReaches
    }

    override func sendEvent(_ event: NSEvent) {
        if closesOnEscape(event) { return onEscape() }
        if movesOutOfReach(event) { return }
        if event.type == .leftMouseDown, keyboardCaptureAllowed, !yieldsKeyboard() {
            if !NSApp.isActive {
                previousApp = NSWorkspace.shared.frontmostApplication
                ComputerTrace.focus("NotchWindow click NSApp.activate")
                NSApp.activate()
            }
            // AppKit asks only the view under the pointer whether it takes a first click, and the scroll views and text view inside the SwiftUI tree say no. A key window has no first click to refuse.
            if !isKeyWindow { makeKey() }
        }
        super.sendEvent(event)
    }

    private func returnFocus() {
        defer { previousApp = nil }
        guard NSApp.isActive, let previousApp, !previousApp.isTerminated else { return }
        ComputerTrace.focus("NotchWindow returnFocus", target: previousApp.processIdentifier)
        previousApp.activate()
    }
    /// Rick started working in another app while this panel held the keyboard: give up key without handing the front to anyone, since the driver has just put that app there.
    func releaseKeyboardForWork() {
        guard isKeyWindow else { return }
        makeFirstResponder(nil)
        resignKey()
    }
    /// The panel never activates the app, so AppKit does not offer its shortcuts to the main menu. Offering them here makes the Edit and Chat menus work while the panel is key,
    /// and the editing keys still reach a field when the menu has no item for them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || NSApp.mainMenu?.performKeyEquivalent(with: event) == true || forwardsEditing(event)
    }

    private func forwardsEditing(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let action: Selector? = switch (event.modifierFlags.intersection([.command, .shift, .option, .control]), event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "c"): #selector(NSText.copy(_:))
        case (.command, "x"): #selector(NSText.cut(_:))
        case (.command, "v"): #selector(NSText.paste(_:))
        case (.command, "a"): #selector(NSText.selectAll(_:))
        case (.command, "z"): Selector(("undo:"))
        case ([.command, .shift], "z"): Selector(("redo:"))
        default: nil
        }
        return action.map { NSApp.sendAction($0, to: nil, from: self) } ?? false
    }

    override var canBecomeKey: Bool { keyboardCaptureAllowed && !yieldsKeyboard() }
    override var canBecomeMain: Bool { false }
    /// The notch sits over the menu-bar strip, so AppKit must not push the frame below it when the window is ordered in.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private extension NSView {
    func firstDescendant<T: NSView>(ofType: T.Type) -> T? {
        for view in subviews { if let hit = view as? T ?? view.firstDescendant(ofType: T.self) { return hit } }
        return nil
    }
}

/// The panel never becomes key, so views must accept the first mouse click
/// or taps get swallowed by window activation.
final class NotchHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
