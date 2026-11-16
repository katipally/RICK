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

    /// A composer with focus in a panel's window, and the number of times it asked the system to stop dictating.
    private func dictatingComposer() throws -> (vm: NotchViewModel, window: NSWindow, composer: ComposerNSTextView, stops: () -> Int) {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        let composer = ComposerNSTextView(usingTextLayoutManager: true)
        composer.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        window.contentView?.addSubview(composer)
        vm.attach(window: window)
        var stops = 0
        composer.stopDictation = { stops += 1 }
        XCTAssertTrue(window.makeFirstResponder(composer))
        composer.setMarkedText("hello", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        return (vm, window, composer, { stops })
    }

    func testChangingTabOrModeEndsTheComposersTextInput() throws {
        let (vm, window, composer, stops) = try dictatingComposer()
        func focus() { XCTAssertTrue(window.makeFirstResponder(composer)); XCTAssertTrue(window.firstResponder === composer) }
        vm.select(.settings)
        XCTAssertFalse(window.firstResponder === composer, "leaving Chats resigns the field so the system's dictation window goes with it")
        XCTAssertEqual(stops(), 1, "and dictation is told to stop, since it outlives the field's focus")
        vm.select(.chats, landing: .live)
        focus()
        vm.select(.chats, landing: .list)
        XCTAssertFalse(window.firstResponder === composer, "the chats list moves the composer too")
        XCTAssertEqual(stops(), 2)
        focus()
        vm.select(.chats, landing: .list)
        XCTAssertTrue(window.firstResponder === composer, "nothing moved, so focus stays")
        XCTAssertEqual(stops(), 2, "and dictation goes on")
    }

    func testLeavingTheComposerKeepsWhatDictationHeard() throws {
        let (vm, _, composer, _) = try dictatingComposer()
        XCTAssertTrue(composer.hasMarkedText())
        vm.select(.routines)
        XCTAssertFalse(composer.hasMarkedText(), "the heard words are committed, not left as a hypothesis")
        XCTAssertEqual(composer.string, "hello", "and they stay in the field, unsent")
    }

    func testClosingThePanelEndsDictation() throws {
        let (vm, window, composer, stops) = try dictatingComposer()
        vm.open(on: .chats)
        vm.close()
        XCTAssertEqual(stops(), 1)
        XCTAssertFalse(window.firstResponder === composer)
        XCTAssertEqual(composer.string, "hello")
        vm.close()
        XCTAssertEqual(stops(), 1, "closing a closed panel does nothing")
    }

    func testTabChangeWithoutTheComposerFocusedLeavesDictationAlone() throws {
        let (vm, window, _, stops) = try dictatingComposer()
        window.makeFirstResponder(nil)
        vm.select(.settings)
        XCTAssertEqual(stops(), 0, "Rick's own voice and other apps' fields are not the composer's to stop")
    }

    func testEscapeInTheComposerStopsDictation() throws {
        let (_, _, composer, stops) = try dictatingComposer()
        func key(_ code: UInt16, _ characters: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        composer.keyDown(with: try key(0, "a"))
        XCTAssertEqual(stops(), 0)
        composer.keyDown(with: try key(53, "\u{1b}"))
        XCTAssertEqual(stops(), 1)
    }
}
