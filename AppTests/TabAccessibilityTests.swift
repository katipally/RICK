@testable import Rick
import AppKit
import RChat
import RHome
import RStore
import SwiftUI
import XCTest

/// The real panel in a hosting view, read the way VoiceOver reads it: what a tab that is not showing leaves in the accessibility tree.
@MainActor
final class TabAccessibilityTests: XCTestCase {
    private struct Element {
        let role: String
        let label: String
        let depth: Int
    }

    /// Chats' own controls, none of which any other tab has.
    private static let chatsLabels: Set<String> = ["Side chat", "New chat", "Search", "No conversations yet", "Main", "Side", "Tasks", "Apple Intelligence"]
    private static let tabTitles = ["Chats", "Routines", "Connections", "Settings"]

    private func panel(landing: NotchViewModel.ChatsMode) throws -> (NotchViewModel, NSHostingView<NotchView>) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("rkx" + UUID().uuidString.prefix(6), isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let core = RickCore(database: database, home: home)
        let chat = ChatStore(core: core, sessions: SessionManager(database: database))
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        vm.open(on: .chats, landing: landing)
        let host = NSHostingView(rootView: NotchView(vm: vm, core: core, chat: chat, voice: nil))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: vm.windowSize), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil); window.contentView = nil }
        // SwiftUI builds its accessibility tree only once an assistive client is attached; this is the switch such a client flips.
        NSApp.perform(NSSelectorFromString("accessibilitySetEnhancedUserInterfaceAttribute:"), with: NSNumber(value: true))
        return (vm, host)
    }

    /// Every node under the hosting view, SwiftUI's own and AppKit's, in tree order.
    private func elements(in root: NSView) -> [Element] {
        var found: [Element] = []
        func attribute(_ node: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }
        func walk(_ node: Any, _ depth: Int) {
            guard depth < 60, let object = node as? NSObject else { return }
            let text = ["accessibilityTitle", "accessibilityLabel", "accessibilityValue"].compactMap { attribute(object, $0) as? String }.filter { !$0.isEmpty }
            found.append(Element(role: attribute(object, "accessibilityRole") as? String ?? "", label: text.joined(separator: " | "), depth: depth))
            (attribute(object, "accessibilityChildren") as? [Any] ?? []).forEach { walk($0, depth + 1) }
        }
        (root.accessibilityChildren() ?? []).forEach { walk($0, 0) }
        return found
    }

    private func dump(_ elements: [Element]) -> String {
        elements.map { String(repeating: " ", count: $0.depth) + "\($0.role) [\($0.label)]" }.joined(separator: "\n")
    }

    private func settle(_ host: NSView, _ seconds: Double) async throws {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
    }

    /// Past the tab swap and the fence's wait, with room to spare.
    private func awaySettle(_ host: NSView) async throws { try await settle(host, 3) }

    private func assertOnlyTheTabBar(_ elements: [Element], _ context: String) {
        let labels = Set(elements.map(\.label))
        XCTAssertTrue(labels.isDisjoint(with: Self.chatsLabels), "\(context): Chats' controls are still exposed: \(labels.intersection(Self.chatsLabels))\n\(dump(elements))")
        let groups = elements.indices.filter { elements[$0].depth == 0 && elements[$0].role == "AXGroup" }
        let bar = groups.first.map { start in elements[(start + 1)...].prefix { $0.depth > 0 }.map(\.label) }
        XCTAssertEqual(bar, Self.tabTitles, "\(context): the notch's tabs are exposed once, in order\n\(dump(elements))")
        XCTAssertEqual(elements.filter { $0.depth == 0 && $0.role == "AXButton" && Self.tabTitles.contains($0.label) }.count, 0, "\(context): no second set of tab buttons at the top\n\(dump(elements))")
    }

    func testTabsThatAreNotShowingLeaveTheListOutOfTheTree() async throws {
        let (vm, host) = try panel(landing: .list)
        try await settle(host, 1.5)
        let shown = elements(in: host)
        XCTAssertTrue(Set(shown.map(\.label)).isSuperset(of: ["New chat", "Main"]), "the list is there while Chats shows\n\(dump(shown))")
        assertOnlyTheTabBar(shown.filter { !Self.chatsLabels.contains($0.label) }, "Chats shown")
        for tab in [NotchViewModel.Tab.settings, .routines, .connections] {
            vm.select(tab)
            try await awaySettle(host)
            assertOnlyTheTabBar(elements(in: host), "\(tab) shown")
        }
    }

    func testTheConversationsControlsLeaveTheTreeToo() async throws {
        let (vm, host) = try panel(landing: .live)
        try await settle(host, 1.5)
        let folded = elements(in: host)
        XCTAssertFalse(folded.contains { $0.label == "New chat" }, "a compact reply folds the bar away, so its buttons are not exposed\n\(dump(folded))")
        vm.setHomeHistoryExtra(100)
        try await settle(host, 1.5)
        let shown = elements(in: host)
        XCTAssertTrue(shown.contains { $0.label == "New chat" }, "the back and new chat buttons are there while the grown conversation shows\n\(dump(shown))")
        vm.select(.settings)
        try await awaySettle(host)
        assertOnlyTheTabBar(elements(in: host), "Settings shown over the conversation")
    }

    func testComingBackBringsTheKeptTabBackIntact() async throws {
        let (vm, host) = try panel(landing: .list)
        try await settle(host, 1.5)
        vm.select(.settings)
        try await awaySettle(host)
        vm.select(.chats, landing: .list)
        try await settle(host, 2)
        let back = elements(in: host)
        XCTAssertTrue(Set(back.map(\.label)).isSuperset(of: ["New chat", "Main", "Side", "Tasks"]), "the list is exposed again\n\(dump(back))")
        XCTAssertTrue(back.contains { $0.role == "AXTextField" }, "and so is its search field, which only the fence hides\n\(dump(back))")
    }
}
