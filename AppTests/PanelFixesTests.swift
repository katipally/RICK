@testable import Rick
import AppKit
import MarkdownUI
import Observation
import SwiftUI
import XCTest

@Observable @MainActor
private final class Toggle {
    var shown = true
}

private struct KeptProbe: View {
    let toggle: Toggle
    var body: some View {
        ZStack {
            VStack { ScrollView { Text("transcript") }; TextField("field", text: .constant("")) }
                .rickKept(shown: toggle.shown, slide: 10)
            ScrollView { Text("other tab") }
        }
    }
}

@MainActor
final class PanelFixesTests: XCTestCase {
    private func host<V: View>(_ view: V, width: CGFloat = 480, height: CGFloat = 300, wait: TimeInterval = 0.8) -> (NSHostingView<some View>, NSWindow) {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(wait))
        return (host, window)
    }

    private func descendants<T: NSView>(of view: NSView, _ type: T.Type) -> [T] {
        view.subviews.flatMap { (($0 as? T).map { [$0] } ?? []) + descendants(of: $0, type) }
    }

    func testCodeBlockScrollsAtEveryWidthAndFillsTheOfferedWidth() {
        let long = String(repeating: "let value = compute(argument) + other(p);", count: 6)
        for width in [180.0, 480, 900] {
            let (view, window) = host(Markdown("Text\n\n```swift\n\(long)\nshort\n```").markdownTheme(.rick).padding(.horizontal, 20), width: width + 40)
            let scroll = descendants(of: view, NSScrollView.self).first
            XCTAssertEqual(scroll?.frame.width ?? 0, width, accuracy: 1, "the block fills the width offered, at \(width)")
            XCTAssertGreaterThan(scroll?.documentView?.frame.width ?? 0, width, "the long line is reachable by scrolling")
            window.close()
        }
    }

    func testShortCodeStillFillsTheBlockSoNothingHugsAMeasuredWidth() {
        let (view, window) = host(Markdown("```\nx\n```").markdownTheme(.rick).padding(.horizontal, 20), width: 520)
        XCTAssertEqual(descendants(of: view, NSScrollView.self).first?.frame.width ?? 0, 480, accuracy: 1)
        window.close()
    }

    func testAKeptTabLeavesTheAccessibilityTreeOnceFadedAndComesBackWithoutRebuilding() async throws {
        let toggle = Toggle()
        let (view, window) = host(KeptProbe(toggle: toggle))
        let scrolls = { self.descendants(of: view, NSScrollView.self) }
        XCTAssertEqual(scrolls().count, 2)
        XCTAssertTrue(scrolls().allSatisfy { !$0.isHiddenOrHasHiddenAncestor })
        let kept = Set(scrolls().map(ObjectIdentifier.init))
        toggle.shown = false
        try await Task.sleep(for: .seconds(1.5))
        let hidden = scrolls().filter { $0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(hidden.count, 1, "only the kept tab's scroll view is hidden; the other tab's is not")
        XCTAssertTrue(hidden.allSatisfy { kept.contains(ObjectIdentifier($0)) })
        toggle.shown = true
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual(scrolls().filter(\.isHiddenOrHasHiddenAncestor).count, 0)
        XCTAssertEqual(Set(scrolls().map(ObjectIdentifier.init)), kept, "the views were kept, not rebuilt")
        window.close()
    }

    /// A composer with focus in a panel's window and some marked text in it.
    private func markedComposer() throws -> (vm: NotchViewModel, window: NSWindow, composer: ComposerNSTextView) {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        let composer = ComposerNSTextView(usingTextLayoutManager: true)
        composer.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        window.contentView?.addSubview(composer)
        vm.attach(window: window)
        XCTAssertTrue(window.makeFirstResponder(composer))
        composer.setMarkedText("hello", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        return (vm, window, composer)
    }

    func testChangingTabOrModeEndsTheComposersTextInput() throws {
        let (vm, window, composer) = try markedComposer()
        func focus() { XCTAssertTrue(window.makeFirstResponder(composer)); XCTAssertTrue(window.firstResponder === composer) }
        vm.select(.settings)
        XCTAssertFalse(window.firstResponder === composer, "leaving Chats resigns the field")
        vm.select(.chats, landing: .live)
        focus()
        vm.select(.chats, landing: .list)
        XCTAssertFalse(window.firstResponder === composer, "the chats list moves the composer too")
        focus()
        vm.select(.chats, landing: .list)
        XCTAssertTrue(window.firstResponder === composer, "nothing moved, so focus stays")
    }

    func testLeavingTheComposerKeepsItsMarkedText() throws {
        let (vm, _, composer) = try markedComposer()
        XCTAssertTrue(composer.hasMarkedText())
        vm.select(.routines)
        XCTAssertFalse(composer.hasMarkedText(), "marked text is committed, not left as a hypothesis")
        XCTAssertEqual(composer.string, "hello", "and it stays in the field, unsent")
    }

    func testClosingThePanelResignsTheComposer() throws {
        let (vm, window, composer) = try markedComposer()
        vm.open(on: .chats)
        vm.close()
        XCTAssertFalse(window.firstResponder === composer)
        XCTAssertEqual(composer.string, "hello")
    }
}
