@testable import Rick
import AppKit
import Foundation
import RChat
import SwiftUI
import XCTest

@MainActor
final class ComposerTextViewTests: XCTestCase {
    private let picture = Attachment(filename: "shot.png", image: ImageSource(mediaType: "image/png", base64Data: "aGk="))
    private let slack = Mention(kind: .app, name: "Slack", text: "Use the Slack app")
    private let plan = Mention(kind: .skill, name: "plan", text: "$plan")

    private func attributed(_ draft: [ComposerSegment]) -> NSAttributedString {
        ComposerStorage.attributed(draft, attributes: ComposerNSTextView.attributes, font: ComposerNSTextView.font, scale: 2)
    }

    func testComposerNeverOffersSystemWritingTools() throws {
        var draft: [ComposerSegment] = []
        let host = NSHostingView(rootView: ComposerTextView(draft: Binding(get: { draft }, set: { draft = $0 }), focused: .constant(true), isEditable: true, editor: ComposerEditor(),
                                                            draftID: 0, canAttach: true, attachCharacters: 0, onCaret: { _ in }, onNotice: { _ in }, onReturn: { false }, onTab: { false }, onMove: { _ in false }, onEscape: { false }))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(host.firstDescendantTextView())
        XCTAssertEqual(editor.writingToolsBehavior, .none)
    }

    func testTextChipTextRoundTripsInOrder() {
        let draft: [ComposerSegment] = [.text("this image "), .attachment(picture), .text(" then "), .mention(slack), .text(" done")]
        XCTAssertEqual(ComposerStorage.segments(from: attributed(draft)), draft)
    }

    func testEachChipIsOneCharacter() {
        let text = attributed([.text("ab"), .attachment(picture), .mention(plan), .text("cd")])
        XCTAssertEqual(text.length, 2 + 1 + 1 + 2)
        XCTAssertEqual(text.string, "ab\u{FFFC}\u{FFFC}cd")
    }

    func testChipsAtTheEdgesAndBackToBackSurvive() {
        let draft: [ComposerSegment] = [.mention(plan), .mention(slack), .attachment(picture)]
        XCTAssertEqual(ComposerStorage.segments(from: attributed(draft)), draft)
    }

    func testEmptyDraftIsEmpty() {
        XCTAssertEqual(attributed([]).length, 0)
        XCTAssertEqual(ComposerStorage.segments(from: attributed([])), [])
        XCTAssertEqual(ComposerStorage.segments(from: attributed([.text("")])), [])
    }

    func testReadingBackNormalizesTextRuns() {
        let text = NSMutableAttributedString(attributedString: attributed([.text("a"), .mention(plan), .text("b")]))
        text.deleteCharacters(in: NSRange(location: 1, length: 1))
        XCTAssertEqual(ComposerStorage.segments(from: text), [.text("ab")])
    }

    func testAForeignAttachmentIsDropped() {
        let text = NSMutableAttributedString(string: "a")
        text.append(NSAttributedString(attachment: NSTextAttachment()))
        text.append(NSAttributedString(string: "b"))
        XCTAssertEqual(ComposerStorage.segments(from: text), [.text("ab")])
    }

    func testChipsAreRenderedOnTheBaseline() throws {
        let text = attributed([.mention(slack)])
        let chip = try XCTUnwrap(text.attribute(.attachment, at: 0, effectiveRange: nil) as? ChipAttachment)
        let image = try XCTUnwrap(chip.image)
        XCTAssertEqual(chip.bounds.width, image.size.width, accuracy: 0.01)
        XCTAssertEqual(chip.bounds.minY, ComposerNSTextView.font.descender, accuracy: 0.01)
        XCTAssertEqual(chip.bounds.height, ceil(ComposerNSTextView.font.ascender - ComposerNSTextView.font.descender), accuracy: 0.5)
        XCTAssertEqual(image.accessibilityDescription, "Slack")
    }

    func testALongLabelStaysWithinAFewEms() throws {
        let long = Attachment(filename: String(repeating: "very-long-name", count: 20) + ".txt", text: "x")
        let chip = try XCTUnwrap(attributed([.attachment(long)]).attribute(.attachment, at: 0, effectiveRange: nil) as? ChipAttachment)
        XCTAssertLessThan(chip.bounds.width, 16 * ComposerNSTextView.font.pointSize)
    }

    func testTheTokenIsReadFromTheTextAfterTheLastChip() {
        let text = attributed([.text("see @a "), .mention(plan), .text("and @re")]).string as NSString
        XCTAssertEqual(ComposerStorage.textBeforeCaret(in: text, caret: text.length), "and @re")
        XCTAssertEqual(ComposerStorage.textBeforeCaret(in: text, caret: 5), "see @")
        XCTAssertEqual(ComposerStorage.textBeforeCaret(in: text, caret: 0), "")
        let chipFirst = attributed([.mention(plan), .text("@x")]).string as NSString
        XCTAssertEqual(MentionTrigger.parse(ComposerStorage.textBeforeCaret(in: chipFirst, caret: chipFirst.length)), MentionTrigger(head: "", query: "x"))
    }

    // MARK: - The text view

    private func makeView(_ draft: [ComposerSegment] = []) -> ComposerNSTextView {
        let view = ComposerNSTextView(usingTextLayoutManager: true)
        view.isRichText = true
        view.textContainerInset = NSSize(width: 16, height: 8)
        view.textContainer?.lineFragmentPadding = 0
        view.rebuild(draft)
        return view
    }

    func testRemovingATokenAndInsertingChipsAtItKeepsTheOrder() throws {
        let view = makeView([.text("compare @sl")])
        let anchor = try XCTUnwrap(view.removeBeforeCaret("@sl"))
        XCTAssertEqual(anchor, 8)
        view.insert([.mention(slack), .text(" ")], at: anchor)
        view.insertText("now", replacementRange: view.selectedRange())
        XCTAssertEqual(ComposerStorage.segments(from: try XCTUnwrap(view.textStorage)), [.text("compare "), .mention(slack), .text(" now")])
    }

    func testATokenThatIsNotAtTheCaretIsLeftAlone() {
        let view = makeView([.text("a @sl b")])
        XCTAssertNil(view.removeBeforeCaret("@sl"))
        XCTAssertEqual(view.string, "a @sl b")
    }

    func testAChipInsertedBeforeTheCaretKeepsTheCaretOnItsText() throws {
        let view = makeView([.text("hello")])
        view.setSelectedRange(NSRange(location: 5, length: 0))
        view.insert([.mention(plan)], at: 0)
        XCTAssertEqual(view.selectedRange().location, 6)
        XCTAssertEqual(ComposerStorage.segments(from: try XCTUnwrap(view.textStorage)), [.mention(plan), .text("hello")])
    }

    func testTheFieldIsOneLineWhenEmptyAndThreeAtMost() {
        let view = makeView()
        let one = view.height(fitting: 300)
        view.rebuild([.text("a\nb\nc\nd\ne\nf")])
        let many = view.height(fitting: 300)
        view.rebuild([.text("a\nb\nc")])
        let three = view.height(fitting: 300)
        XCTAssertGreaterThan(one, 0)
        XCTAssertEqual(many, three, accuracy: 0.5)
        XCTAssertGreaterThan(three, one)
        view.rebuild([.text("a")])
        XCTAssertEqual(view.height(fitting: 300), one, accuracy: 0.5)
    }

    func testTheHeightIsLaidOutOnceForTheSameWidthAndText() {
        let view = makeView([.text(String(repeating: "word ", count: 30))])
        let first = view.height(fitting: 300)
        let laidOut = view.measurements
        for _ in 0..<60 { XCTAssertEqual(view.height(fitting: 300), first) }
        XCTAssertEqual(view.measurements, laidOut, "every frame of a morph asks with the same width and text")
        _ = view.height(fitting: 200)
        XCTAssertEqual(view.measurements, laidOut + 1, "a new width is measured")
        view.rebuild([.text("short")])
        _ = view.height(fitting: 200)
        XCTAssertEqual(view.measurements, laidOut + 2, "new text is measured")
        view.insertText("more", replacementRange: NSRange(location: 5, length: 0))
        _ = view.height(fitting: 200)
        XCTAssertEqual(view.measurements, laidOut + 3, "an edit is measured")
    }

    func testAPlainDraftReadsBackWithoutEnumeratingChips() {
        XCTAssertEqual(ComposerStorage.segments(from: NSAttributedString(string: "hello world")), [.text("hello world")])
        XCTAssertEqual(ComposerStorage.segments(from: NSAttributedString(string: "")), [])
    }

    func testAWrappedLineGrowsTheField() {
        let view = makeView([.text(String(repeating: "word ", count: 60))])
        XCTAssertGreaterThan(view.height(fitting: 200), makeView().height(fitting: 200))
    }

    func testAnEmptyLineAfterANewlineGrowsTheField() {
        let view = makeView([.text("a")])
        let one = view.height(fitting: 300)
        view.rebuild([.text("a\n")])
        XCTAssertGreaterThan(view.height(fitting: 300), one)
    }

    func testCommandAAndTheEditShortcutsWorkWithoutTheMenu() throws {
        let view = makeView([.text("hello world")])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.makeFirstResponder(view)
        func press(_ key: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
        }
        XCTAssertTrue(view.performKeyEquivalent(with: try press("a", .command)))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 11))
        XCTAssertFalse(view.performKeyEquivalent(with: try press("a", [.command, .option])))
        view.isEditable = false
        XCTAssertFalse(view.performKeyEquivalent(with: try press("v", .command)))
    }

    func testCommandVPastesThroughTheComposerAndReturnReachesTheHost() throws {
        var returns = 0
        var draft: [ComposerSegment] = []
        let host = NSHostingView(rootView: ComposerTextView(draft: Binding(get: { draft }, set: { draft = $0 }), focused: .constant(true), isEditable: true, editor: ComposerEditor(),
                                                            draftID: 0, canAttach: true, attachCharacters: 0, onCaret: { _ in }, onNotice: { _ in }, onReturn: { returns += 1; return true }, onTab: { false }, onMove: { _ in false }, onEscape: { false }))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(host.firstDescendantTextView())
        window.makeFirstResponder(editor)
        var pasted = 0
        editor.onPaste = { _ in pasted += 1; return true }
        let paste = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
        XCTAssertTrue(editor.performKeyEquivalent(with: paste))
        XCTAssertEqual(pasted, 1)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(returns, 1)
    }
}


private extension NSView {
    func firstDescendantTextView() -> ComposerNSTextView? {
        for view in subviews { if let hit = view as? ComposerNSTextView ?? view.firstDescendantTextView() { return hit } }
        return nil
    }
}
