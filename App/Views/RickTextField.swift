import AppKit
import SwiftUI

/// A text field in the house look whose binding follows every change to its text. SwiftUI's own `TextField` shows a value that Voice Control, Switch Control or another app sets through accessibility, but never reports it to its binding.
struct RickTextField: View {
    let title: LocalizedStringResource
    @Binding var text: String
    /// What the empty field shows when that differs from its accessibility label.
    var prompt: LocalizedStringResource?
    var lines = 1...1
    /// Whether Return starts a new line instead of ending the edit.
    var returnInsertsNewline = false
    /// Whether Apple Writing Tools may rewrite the whole text in place.
    var writingTools = false
    var autocorrects = true
    var focusOnAppear = false
    /// Drops the field's own box, for a field that sits inside a surface of its own.
    var bare = false
    /// Defaults to the body font, or the small control font under `.controlSize(.small)`.
    var font: NSFont?
    var onSubmit: (() -> Void)?

    init(_ title: LocalizedStringResource, text: Binding<String>, prompt: LocalizedStringResource? = nil, lines: ClosedRange<Int> = 1...1, returnInsertsNewline: Bool = false, writingTools: Bool = false, autocorrects: Bool = true, focusOnAppear: Bool = false, bare: Bool = false, font: NSFont? = nil, onSubmit: (() -> Void)? = nil) {
        self.title = title; _text = text; self.prompt = prompt; self.lines = lines; self.returnInsertsNewline = returnInsertsNewline
        self.writingTools = writingTools; self.autocorrects = autocorrects; self.focusOnAppear = focusOnAppear; self.bare = bare; self.font = font; self.onSubmit = onSubmit
    }

    @State private var focused = false

    var body: some View {
        let field = Field(title: title, text: $text, focused: $focused, prompt: prompt, lines: lines, returnInsertsNewline: returnInsertsNewline, writingTools: writingTools, autocorrects: autocorrects, focusOnAppear: focusOnAppear, font: font, onSubmit: onSubmit).frame(maxWidth: .infinity, alignment: .leading)
        if bare { field } else { field.rickField(focused: focused) }
    }

    /// Reports each text change, whether typed or set through accessibility.
    final class Control: NSTextField {
        var onChange: ((String) -> Void)?
        var onFocus: ((Bool) -> Void)?
        var focusOnAppear = false
        var editorDidAppear: ((NSTextView) -> Void)?

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            if let editor = currentEditor() as? NSTextView { editorDidAppear?(editor) }
            onFocus?(true)
            return true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard focusOnAppear, let window else { return }
            focusOnAppear = false
            window.makeFirstResponder(self)
        }

        override func setAccessibilityValue(_ value: Any?) {
            guard let text = value as? String else { return }
            stringValue = text
            onChange?(text)
        }
    }

    struct Field: NSViewRepresentable {
        let title: LocalizedStringResource
        @Binding var text: String
        @Binding var focused: Bool
        let prompt: LocalizedStringResource?
        let lines: ClosedRange<Int>
        let returnInsertsNewline: Bool
        let writingTools: Bool
        let autocorrects: Bool
        let focusOnAppear: Bool
        let font: NSFont?
        let onSubmit: (() -> Void)?

        private func resolvedFont(_ context: Context) -> NSFont {
            font ?? (context.environment.controlSize == .small ? .systemFont(ofSize: NSFont.systemFontSize(for: .small)) : .rickBody)
        }

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeNSView(context: Context) -> Control {
            let field = Control()
            let wraps = lines.upperBound > 1
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = resolvedFont(context)
            field.textColor = NSColor(.rickTextPrimary)
            field.cell?.wraps = wraps
            field.cell?.isScrollable = !wraps
            field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.delegate = context.coordinator
            field.target = context.coordinator
            field.action = #selector(Coordinator.submit)
            field.focusOnAppear = focusOnAppear
            field.editorDidAppear = { [weak coordinator = context.coordinator] in coordinator?.configure($0) }
            field.onFocus = { [weak coordinator = context.coordinator] focus in Task { @MainActor in coordinator?.parent.focused = focus } }
            field.onChange = { [weak coordinator = context.coordinator, unowned field] in coordinator?.push($0, from: field) }
            return field
        }

        func updateNSView(_ field: Control, context: Context) {
            context.coordinator.parent = self
            let font = resolvedFont(context)
            if field.font != font { field.font = font }
            if field.stringValue != text { field.stringValue = text }
            field.setAccessibilityLabel(String(localized: title))
            field.placeholderAttributedString = NSAttributedString(string: String(localized: prompt ?? title), attributes: [.font: font, .foregroundColor: NSColor(.rickPlaceholder)])
        }

        /// Width is what the parent offers; height is the text wrapped to that width, kept between the line limits.
        func sizeThatFits(_ proposal: ProposedViewSize, nsView field: Control, context: Context) -> CGSize? {
            let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 120
            guard let cell = field.cell else { return nil }
            let one = NSTextFieldCell(textCell: "X")
            one.font = field.font
            let line = NSLayoutManager().defaultLineHeight(for: field.font ?? .rickBody), base = one.cellSize.height
            let wrapped = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height
            return CGSize(width: width, height: min(max(wrapped, base + CGFloat(lines.lowerBound - 1) * line), base + CGFloat(lines.upperBound - 1) * line))
        }

        @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
            var parent: Field
            private var restoreEditor: (() -> Void)?
            init(_ parent: Field) { self.parent = parent }

            /// Hands the text to the binding, then shows what the binding kept, since a binding may trim or cap it.
            func push(_ text: String, from field: NSTextField) {
                parent.text = text
                if parent.text != text { field.stringValue = parent.text }
            }

            @objc func submit() { parent.onSubmit?() }

            func controlTextDidChange(_ notification: Notification) {
                guard let field = notification.object as? NSTextField else { return }
                push(field.stringValue, from: field)
            }

            /// The field editor is shared by every field in the window, so what this field changes on it is put back when editing ends.
            func configure(_ editor: NSTextView) {
                let spelling = editor.isAutomaticSpellingCorrectionEnabled, behavior = editor.writingToolsBehavior
                if !parent.autocorrects { editor.isAutomaticSpellingCorrectionEnabled = false }
                if parent.writingTools { editor.writingToolsBehavior = .complete }
                restoreEditor = { [weak editor] in editor?.isAutomaticSpellingCorrectionEnabled = spelling; editor?.writingToolsBehavior = behavior }
            }

            func controlTextDidEndEditing(_ notification: Notification) {
                restoreEditor?()
                restoreEditor = nil
            }

            func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
                guard parent.returnInsertsNewline, selector == #selector(NSResponder.insertNewline(_:)) else { return false }
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
        }
    }
}
