@testable import Rick
import AppKit
import SwiftUI
import XCTest

@MainActor
final class RickTextFieldTests: XCTestCase {
    private final class Box { var text = "" }

    private func host(_ box: Box, lines: ClosedRange<Int> = 1...1, width: CGFloat = 240) -> (NSHostingView<RickTextField>, RickTextField.Control) {
        let binding = Binding(get: { box.text }, set: { box.text = $0 })
        let host = NSHostingView(rootView: RickTextField("Name", text: binding, lines: lines))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
        host.layoutSubtreeIfNeeded()
        return (host, control(in: host)!)
    }

    private func control(in view: NSView) -> RickTextField.Control? {
        (view as? RickTextField.Control) ?? view.subviews.lazy.compactMap { self.control(in: $0) }.first
    }

    func testAValueSetThroughAccessibilityReachesTheBinding() {
        let box = Box()
        let (_, field) = host(box)
        field.setAccessibilityValue("Water the plants")
        XCTAssertEqual(box.text, "Water the plants")
        XCTAssertEqual(field.stringValue, "Water the plants")
    }

    func testABareFieldKeepsItsLabelAndTakesTheFontItIsGiven() {
        let box = Box()
        let binding = Binding(get: { box.text }, set: { box.text = $0 })
        let host = NSHostingView(rootView: RickTextField("Search chats", text: binding, prompt: "Search conversations", bare: true, font: .rickCaption))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        host.layoutSubtreeIfNeeded()
        let field = control(in: host)!
        XCTAssertEqual(field.accessibilityLabel(), "Search chats")
        XCTAssertEqual(field.font, .rickCaption)
        field.setAccessibilityValue("rick")
        XCTAssertEqual(box.text, "rick")
    }

    func testTypedTextReachesTheBinding() {
        let box = Box()
        let (_, field) = host(box)
        field.stringValue = "Typed"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        XCTAssertEqual(box.text, "Typed")
    }

    func testAChangeMadeToTheModelShowsInTheField() {
        let box = Box()
        let (host, field) = host(box)
        field.setAccessibilityValue("old")
        host.rootView = RickTextField("Name", text: .constant("from the model"))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(field.stringValue, "from the model")
    }

    private func height(of text: String, lines: ClosedRange<Int>, width: CGFloat) -> CGFloat {
        NSHostingView(rootView: RickTextField("Name", text: .constant(text), lines: lines).frame(width: width)).fittingSize.height
    }

    func testAFieldGrowsWithItsTextBetweenItsLineLimits() {
        let empty = height(of: "", lines: 1...3, width: 120)
        let few = height(of: String(repeating: "word ", count: 5), lines: 1...3, width: 120)
        let many = height(of: String(repeating: "word ", count: 400), lines: 1...3, width: 120)
        XCTAssertGreaterThan(few, empty)
        XCTAssertGreaterThan(many, few)
        XCTAssertEqual(height(of: String(repeating: "word ", count: 4_000), lines: 1...3, width: 120), many, "past the line limit the field stops growing")
        XCTAssertEqual(height(of: String(repeating: "word ", count: 400), lines: 1...1, width: 120), empty, "a one-line field never grows")
    }

    func testASwitchWithoutItsLabelTakesOnlyItsOwnWidth() {
        let lone = NSHostingView(rootView: Toggle("On", isOn: .constant(true)).toggleStyle(RickToggleStyle(showsLabel: false)))
        XCTAssertEqual(lone.fittingSize.width, RickSize.switchTrack.width, accuracy: 0.5)
    }

    func testAToggleWithAHiddenLabelKeepsItsAccessibilityNameAndTakesOnlyItsOwnWidth() throws {
        let host = NSHostingView(rootView: Toggle("", isOn: .constant(true)).labelsHidden().accessibilityLabel("list in Notes").toggleStyle(RickToggleStyle(showsLabel: false)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil); window.contentView = nil }
        NSApp.perform(NSSelectorFromString("accessibilitySetEnhancedUserInterfaceAttribute:"), with: NSNumber(value: true))
        let toggle = try XCTUnwrap(host.accessibilityChildren()?.first as? NSObject)
        let label = toggle.perform(NSSelectorFromString("accessibilityLabel"))?.takeUnretainedValue() as? String
        XCTAssertEqual(label, "list in Notes")
        XCTAssertEqual(host.fittingSize.width, RickSize.switchTrack.width, accuracy: 0.5)
    }

    func testReturnRunsOnSubmit() {
        var submitted = 0
        let host = NSHostingView(rootView: RickTextField("Name", text: .constant(""), onSubmit: { submitted += 1 }))
        host.layoutSubtreeIfNeeded()
        let field = control(in: host)!
        _ = field.target?.perform(field.action, with: field)
        XCTAssertEqual(submitted, 1)
    }

    func testABindingThatCapsTheTextShowsTheCap() {
        let box = Box()
        let binding = Binding(get: { box.text }, set: { box.text = String($0.prefix(3)) })
        let host = NSHostingView(rootView: RickTextField("Name", text: binding))
        host.layoutSubtreeIfNeeded()
        let field = control(in: host)!
        field.setAccessibilityValue("abcdef")
        XCTAssertEqual(field.stringValue, "abc")
    }

    func testWritingToolsAndAutocorrectApplyWhileEditingOnly() throws {
        let host = NSHostingView(rootView: RickTextField("Prompt", text: .constant("x"), writingTools: true, autocorrects: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let field = control(in: host)!
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.writingToolsBehavior, .complete)
        XCTAssertFalse(editor.isAutomaticSpellingCorrectionEnabled)
        window.makeFirstResponder(nil)
        XCTAssertNotEqual(editor.writingToolsBehavior, .complete)
    }
}
