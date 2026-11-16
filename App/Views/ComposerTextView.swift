import AppKit
import RChat
import SwiftUI

/// The draft as the editor holds it: text, with each chip a single U+FFFC that carries its segment.
enum ComposerStorage {
    static let chipCharacter = "\u{FFFC}"

    @MainActor static func attributed(_ draft: [ComposerSegment], attributes: [NSAttributedString.Key: Any], font: NSFont, scale: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for segment in draft {
            guard case .text(let text) = segment else {
                let chip = ChipAttachment(segment)
                chip.render(font: font, scale: scale)
                let glyph = NSMutableAttributedString(attachment: chip)
                glyph.addAttributes(attributes, range: NSRange(location: 0, length: glyph.length))
                result.append(glyph)
                continue
            }
            result.append(NSAttributedString(string: text, attributes: attributes))
        }
        return result
    }

    /// Text between chips and the chips themselves, in order. A foreign attachment is dropped. O(length).
    static func segments(from text: NSAttributedString) -> [ComposerSegment] {
        let string = text.string as NSString
        // Most drafts hold no chip, and then there is nothing to enumerate.
        if string.range(of: chipCharacter).location == NSNotFound { return string.length == 0 ? [] : [.text(string as String)] }
        var segments: [ComposerSegment] = []
        var read = 0
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value is NSTextAttachment else { return }
            if range.location > read { segments.append(.text(string.substring(with: NSRange(location: read, length: range.location - read)))) }
            if let chip = value as? ChipAttachment { segments.append(chip.segment) }
            read = NSMaxRange(range)
        }
        if read < string.length { segments.append(.text(string.substring(from: read))) }
        return segments.normalized
    }

    /// The text from the last chip before `caret` up to it: what an `@` token is read from, since a token never reaches across a chip.
    static func textBeforeCaret(in text: NSString, caret: Int) -> String {
        let caret = min(max(caret, 0), text.length)
        let chip = text.range(of: chipCharacter, options: .backwards, range: NSRange(location: 0, length: caret))
        let start = chip.location == NSNotFound ? 0 : NSMaxRange(chip)
        return text.substring(with: NSRange(location: start, length: caret - start))
    }
}

/// How the composer reaches into its text view: to take the typed `@` token out, and to put chips where the token was or where a paste landed.
@MainActor final class ComposerEditor {
    fileprivate weak var view: ComposerNSTextView?

    /// Removes `token` when it ends at the caret and returns where it began, for `insert`.
    func removeToken(_ token: String) -> Int? { view?.removeBeforeCaret(token) }

    /// Puts `segments` at `location`, or at the caret when nil, and keeps the caret where it was relative to the text.
    func insert(_ segments: [ComposerSegment], at location: Int?) { view?.insert(segments, at: location) }
}

final class ComposerNSTextView: NSTextView {
    var onPaste: ((NSPasteboard) -> Bool)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var onFocusChange: (() -> Void)?
    /// The system's dictation is not tied to focus: it keeps listening, with its orb over the panel, after the field resigns. `stopDictation:` is the action of the Edit menu's Stop Dictation item and has no public API.
    var stopDictation: () -> Void = { NSApp.sendAction(Selector(("stopDictation:")), to: nil, from: nil) }
    private let placeholder = NSAttributedString(string: String(localized: "Ask Rick…"), attributes: [.font: NSFont.rickInput, .foregroundColor: NSColor.white.withAlphaComponent(0.45)])

    static let font = NSFont.rickInput
    static let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]

    private static let lineHeight = ceil(font.ascender - font.descender + font.leading)
    /// Centres one line in the composer's height, so a one-line draft is exactly as tall as the row.
    static let verticalInset = max(RickSpacing.md, (NotchMetrics.composerButton - lineHeight) / 2)
    /// The height of a one-line draft, which the field's leading mark centres on.
    static let firstLineHeight = lineHeight + 2 * verticalInset
    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    /// Bumped by everything that can change how the text lays out, so a height measured for one version is known good until the next.
    private var layoutVersion = 0
    private var fitted: (width: CGFloat, version: Int, height: CGFloat)?
    /// How many times the whole text was laid out to measure it, for the tests.
    private(set) var measurements = 0

    /// The text's height at `width`, one line to three like the field it replaces; the text scrolls beyond that.
    /// Laid out once per width and text version: the host asks on every frame of a morph, with the same answer.
    func height(fitting width: CGFloat) -> CGFloat {
        if let fitted, fitted.width == width, fitted.version == layoutVersion { return fitted.height }
        let insets = 2 * textContainerInset.height
        guard let layout = textLayoutManager, let container = textContainer else { return Self.lineHeight + insets }
        container.size = NSSize(width: max(width - 2 * textContainerInset.width, 0), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: layout.documentRange)
        measurements += 1
        let height = min(max(layout.usageBoundsForTextContainer.height, Self.lineHeight), 3 * Self.lineHeight) + insets
        fitted = (width, layoutVersion, height)
        return height
    }

    /// Ends the system's dictation and keeps what it heard in the field as ordinary text.
    func endDictation() {
        stopDictation()
        if hasMarkedText() { unmarkText() }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode { stopDictation() }
        super.keyDown(with: event)
    }
    private static let escapeKeyCode: UInt16 = 53

    func rebuild(_ draft: [ComposerSegment]) {
        layoutVersion &+= 1
        textStorage?.setAttributedString(ComposerStorage.attributed(draft, attributes: Self.attributes, font: Self.font, scale: scale))
        typingAttributes = Self.attributes
        setSelectedRange(NSRange(location: textStorage?.length ?? 0, length: 0))
        scrollRangeToVisible(selectedRange())
        undoManager?.removeAllActions()
        needsDisplay = true
    }

    func removeBeforeCaret(_ token: String) -> Int? {
        let caret = selectedRange()
        let length = token.utf16.count
        guard caret.length == 0, caret.location >= length else { return nil }
        let range = NSRange(location: caret.location - length, length: length)
        guard (string as NSString).substring(with: range) == token else { return nil }
        insertText("", replacementRange: range)
        return range.location
    }

    func insert(_ segments: [ComposerSegment], at location: Int?) {
        let caret = selectedRange()
        let at = min(location ?? caret.location, textStorage?.length ?? 0)
        let text = ComposerStorage.attributed(segments, attributes: Self.attributes, font: Self.font, scale: scale)
        insertText(text, replacementRange: NSRange(location: at, length: 0))
        if location != nil { setSelectedRange(NSRange(location: caret.location >= at ? caret.location + text.length : caret.location, length: 0)) }
    }

    // MARK: - Pasteboard

    /// The panel is non-activating and the app is an accessory, so the app is not active and the Edit menu never sees these shortcuts.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (key, modifiers) {
        case ("c", .command): copy(nil)
        case ("a", .command): selectAll(nil)
        case ("x", .command) where isEditable: cut(nil)
        case ("v", .command) where isEditable: paste(nil)
        case ("z", .command) where isEditable: undoManager?.undo()
        case ("z", [.command, .shift]) where isEditable: undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    /// Files and images become chips, which only the composer can load; anything else pastes as plain text.
    override func paste(_ sender: Any?) {
        if onPaste?(.general) != true { pasteAsPlainText(sender) }
    }

    /// Copy, cut and drag carry the text with each chip as its label.
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return false }
        let labels = ComposerSegment.labelText(of: ComposerStorage.segments(from: storage.attributedSubstring(from: selectedRange())))
        return pboard.setString(labels, forType: .string)
    }

    // File drags are left to the panel's drop handlers.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    // MARK: - Drawing and focus

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        placeholder.draw(at: NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height))
    }

    override func didChangeText() {
        super.didChangeText()
        layoutVersion &+= 1
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutVersion &+= 1
        guard let storage = textStorage, let layout = textLayoutManager else { return }
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            (value as? ChipAttachment)?.render(font: Self.font, scale: scale)
        }
        layout.invalidateLayout(for: layout.documentRange)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onFocusChange?()
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChange?() }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?() }
        return resigned
    }
}

/// The composer's editor: typed text with attachments and mentions as chips where they were put. `draft` is the source of truth.
struct ComposerTextView: NSViewRepresentable {
    @Binding var draft: [ComposerSegment]
    @Binding var focused: Bool
    var isEditable: Bool
    let editor: ComposerEditor
    /// Changes whenever the draft is sent or cleared, so a file that was loading when it went knows to drop out.
    var draftID: Int
    /// A pasted file or image becomes an attachment only while no reply is running.
    var canAttach: Bool
    /// How much of a pasted document one attachment may carry.
    var attachCharacters: Int
    /// The text from the last chip to the caret, which an `@` token is read from.
    var onCaret: (String) -> Void
    /// Why a pasted file became a path chip instead of an attachment.
    var onNotice: (String) -> Void
    /// Each returns whether it used the key; false leaves the key to the editor.
    var onReturn: () -> Bool
    var onTab: () -> Bool
    var onMove: (Int) -> Bool
    var onEscape: () -> Bool
    /// Writing Tools opens or closes its own panel over the notch.
    var onWritingTools: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = ComposerNSTextView(usingTextLayoutManager: true)
        textView.delegate = context.coordinator
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.allowedWritingToolsResultOptions = .plainText
        textView.typingAttributes = ComposerNSTextView.attributes
        textView.textContainerInset = NSSize(width: NotchMetrics.markGap * NotchMetrics.composerButton, height: ComposerNSTextView.verticalInset)
        textView.insertionPointColor = .white
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel(String(localized: "Message to Rick"))
        textView.onPaste = { [weak coordinator = context.coordinator] in coordinator?.paste($0) ?? false }
        textView.onFocusChange = { [weak coordinator = context.coordinator] in coordinator?.focusChanged() }
        editor.view = textView
        context.coordinator.textView = textView

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // The panel is dark whatever the system is, as it is in the SwiftUI around it.
        scroll.appearance = NSAppearance(named: .darkAqua)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? ComposerNSTextView else { return }
        context.coordinator.parent = self
        textView.isEditable = isEditable
        textView.isSelectable = isEditable
        // The system's hover affordance (an Ask Siri tile in its own window) outlives the composer once it collapses.
        textView.writingToolsBehavior = isEditable ? .complete : .none
        if !isEditable { onWritingTools(false) }
        context.coordinator.updating = true
        defer { context.coordinator.updating = false }
        context.coordinator.show(draft)
        context.coordinator.syncFocus()
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { coordinator.parent.onWritingTools(false) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let textView = nsView.documentView as? ComposerNSTextView else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? nsView.frame.width
        return CGSize(width: width, height: textView.height(fitting: width))
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: ComposerNSTextView?
        /// Rebuilding the text or moving focus fires selection changes inside `updateNSView`, where the host may not change its state yet.
        var updating = false
        /// The draft the text holds, so a change `show` sees is one from outside and a change the editor made is not shown back to it.
        private var lastSerialized: [ComposerSegment] = []

        init(_ parent: ComposerTextView) { self.parent = parent }

        func show(_ draft: [ComposerSegment]) {
            let draft = draft.normalized
            guard let textView, draft != lastSerialized, !textView.hasMarkedText() else { return }
            lastSerialized = draft
            textView.rebuild(draft)
            // The view is updating, and the host may not change its state until it has finished.
            Task { reportCaret() }
        }

        func syncFocus() {
            guard let textView, let window = textView.window else { return }
            let isFirst = window.firstResponder === textView
            if parent.focused, parent.isEditable, window.canBecomeKey, !isFirst { window.makeFirstResponder(textView) }
            else if !(parent.focused && parent.isEditable), isFirst { window.makeFirstResponder(nil) }
        }

        /// Reports what AppKit did, a moment later because it may have done it while the view was updating.
        func focusChanged() {
            Task {
                guard let textView else { return }
                let isFirst = textView.window?.firstResponder === textView
                if parent.focused != isFirst { parent.focused = isFirst }
            }
        }

        private func reportCaret() {
            guard let textView, let storage = textView.textStorage else { return }
            let caret = textView.selectedRange()
            parent.onCaret(caret.length == 0 ? ComposerStorage.textBeforeCaret(in: storage.mutableString, caret: caret.location) : "")
        }

        // MARK: Editing

        func textDidChange(_ notification: Notification) {
            guard let storage = textView?.textStorage else { return }
            let segments = ComposerStorage.segments(from: storage)
            lastSerialized = segments
            if parent.draft != segments { parent.draft = segments }
            reportCaret()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            // Text typed after a chip must not inherit the chip.
            textView?.typingAttributes = ComposerNSTextView.attributes
            if updating { Task { reportCaret() } } else { reportCaret() }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if textView.hasMarkedText() { return false }
                if (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.shift) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                return parent.onReturn()
            case #selector(NSResponder.insertTab(_:)):
                if !parent.onTab() { textView.window?.selectNextKeyView(nil) }
                return true
            case #selector(NSResponder.moveUp(_:)): return parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): return parent.onMove(1)
            case #selector(NSResponder.cancelOperation(_:)): return parent.onEscape()
            default: return false
            }
        }

        // MARK: Writing Tools

        func textViewWritingToolsWillBegin(_ textView: NSTextView) { parent.onWritingTools(true) }
        func textViewWritingToolsDidEnd(_ textView: NSTextView) { parent.onWritingTools(false) }

        /// Chips are attachments a rewrite would drop, so it leaves them where they are.
        func textView(_ textView: NSTextView, writingToolsIgnoredRangesInEnclosingRange enclosingRange: NSRange) -> [NSValue] {
            guard let storage = textView.textStorage else { return [] }
            var ranges: [NSValue] = []
            storage.enumerateAttribute(.attachment, in: enclosingRange) { value, range, _ in
                if value != nil { ranges.append(NSValue(range: range)) }
            }
            return ranges
        }

        // MARK: Paste

        /// A file or an image is loaded off the main thread and lands as a chip where the caret was, unless the draft was sent or cleared meanwhile.
        func paste(_ board: NSPasteboard) -> Bool {
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                let (anchor, draft, attach) = beginInsert()
                Task {
                    var chips: [ComposerSegment] = []
                    for url in urls {
                        if attach, let attachment = await AttachmentLoader.loadOffMain(url: url, characters: parent.attachCharacters) { chips += [.attachment(attachment), .text(" ")]; continue }
                        if attach, parent.draftID == draft, let notice = AttachmentLoader.cloudNotice(for: url) { parent.onNotice(notice) }
                        chips += [.mention(Mention(kind: .file, name: url.lastPathComponent, text: url.path)), .text(" ")]
                    }
                    finishInsert(chips, at: anchor, draft: draft)
                }
                return true
            }
            // A copied spreadsheet range has a picture and its text; the text is what was meant.
            guard board.string(forType: .string) == nil, let image = NSImage(pasteboard: board) else { return false }
            let (anchor, draft, attach) = beginInsert()
            if attach, let attachment = AttachmentLoader.loadImage(image, filename: String(localized: "Pasted image")) {
                finishInsert([.attachment(attachment), .text(" ")], at: anchor, draft: draft)
            }
            return true
        }

        private func beginInsert() -> (anchor: Int?, draft: Int, attach: Bool) {
            guard let textView else { return (nil, parent.draftID, parent.canAttach) }
            let selection = textView.selectedRange()
            if selection.length > 0 { textView.insertText("", replacementRange: selection) }
            return (selection.location, parent.draftID, parent.canAttach)
        }

        private func finishInsert(_ chips: [ComposerSegment], at anchor: Int?, draft: Int) {
            guard parent.draftID == draft else { return }
            textView?.insert(chips, at: anchor)
        }
    }
}
