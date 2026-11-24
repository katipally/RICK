@testable import Rick
import AppKit
import RChat
import RCore
import RHome
import RStore
import SwiftUI
import XCTest

/// The open panel and the composer tray under it are never taller than half their display together, whatever the tab or the content, and what is taller scrolls inside the panel.
@MainActor
final class PanelHeightCapTests: XCTestCase {
    private static let heights: [CGFloat] = [900, 1117, 1440, 2160]
    private static let tabs = NotchViewModel.Tab.allCases

    /// A display `height` tall far off every real one, with a menu bar on top and a Dock below.
    private func geometry(height: CGFloat, width: CGFloat = 1728, menuBar: CGFloat = 37, dock: CGFloat = 70) -> (frame: CGRect, visible: CGRect) {
        let frame = CGRect(x: -30_000, y: -30_000, width: width, height: height)
        return (frame, CGRect(x: frame.minX, y: frame.minY + dock, width: width, height: height - dock - menuBar))
    }

    private func makeVM(height: CGFloat, width: CGFloat = 1728, dock: CGFloat = 70) throws -> NotchViewModel {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        let display = geometry(height: height, width: width, dock: dock)
        vm.fit(frame: display.frame, visibleFrame: display.visible)
        return vm
    }

    func testEveryTabStopsAtHalfTheDisplayForAnyContentAndScreen() throws {
        for height in Self.heights {
            for width in [1280.0, 1728, 3840] {
                let vm = try makeVM(height: height, width: width)
                let cap = height / 2
                XCTAssertEqual(vm.panelMaxHeight, cap, "\(width)x\(height)")
                for body in [nil, 0, 40, 400, 100_000] as [CGFloat?] {
                    vm.homeBodyHeight = body
                    for tab in Self.tabs {
                        for chats in [NotchViewModel.ChatsMode.live, .list] {
                            let panel = vm.openContentSize(for: tab, chats: chats).height
                            XCTAssertLessThanOrEqual(panel, cap, "\(tab) \(chats) body \(String(describing: body)) at \(width)x\(height)")
                        }
                    }
                }
                vm.homeBodyHeight = 100_000
                XCTAssertEqual(vm.openContentSize(for: .chats, chats: .live).height, cap, "tall content fills the cap exactly at \(width)x\(height)")
                XCTAssertGreaterThan(vm.windowSize.height, cap, "the canvas holds the panel and the tray")
            }
        }
    }

    func testThePanelAndItsTrayTogetherStopAtHalfTheDisplay() throws {
        for height in Self.heights {
            let vm = try makeVM(height: height)
            vm.noteComposerHeight(NotchMetrics.composerButton)
            let tray = NotchMetrics.trayGap + NotchMetrics.composerButton
            XCTAssertEqual(vm.panelMaxHeight, height / 2 - tray, "\(height)")
            vm.homeBodyHeight = 100_000
            for tab in Self.tabs {
                for chats in [NotchViewModel.ChatsMode.live, .list] {
                    let body = vm.openContentSize(for: tab, chats: chats).height
                    XCTAssertLessThanOrEqual(body + tray, height / 2, "\(tab) \(chats) at \(height)")
                    XCTAssertLessThanOrEqual(vm.screenFrame.maxY - body - tray, vm.screenFrame.maxY, "within the display")
                    XCTAssertGreaterThanOrEqual(vm.screenFrame.maxY - body - tray, vm.visibleFrame.minY, "above the Dock")
                }
            }
            XCTAssertEqual(vm.openContentSize(for: .chats, chats: .live).height + tray, height / 2, "tall content fills what the tray leaves at \(height)")
        }
    }

    func testATabWithoutATrayKeepsTheFullCap() throws {
        let vm = try makeVM(height: 900)
        vm.noteComposerHeight(NotchMetrics.composerButton)
        XCTAssertLessThan(vm.panelMaxHeight, 450)
        vm.noteComposerHeight(0)
        XCTAssertEqual(vm.panelMaxHeight, 450, "the composer left, so nothing is under the panel")
    }

    func testTheCanvasHoldsStillWhileTheTrayComesAndGoes() throws {
        let vm = try makeVM(height: 900)
        let bare = vm.windowSize
        for tray in [NotchMetrics.composerButton, 120, 300, 0] as [CGFloat] {
            vm.noteComposerHeight(tray)
            XCTAssertEqual(vm.windowSize, bare, "tray \(tray)")
        }
    }

    func testATallTrayFromMultiLineInputTakesItsShareAndGivesItBack() throws {
        let vm = try makeVM(height: 900)
        vm.homeBodyHeight = 100_000
        let tray = { (height: CGFloat) in NotchMetrics.trayGap + height }
        var last = vm.openContentSize(for: .chats).height
        for field in [NotchMetrics.composerButton, 90, 160, 240] as [CGFloat] {
            vm.noteComposerHeight(field)
            XCTAssertEqual(vm.openContentSize(for: .chats).height + tray(field), 450, "field \(field)")
            XCTAssertLessThanOrEqual(vm.openContentSize(for: .chats).height, last)
            last = vm.openContentSize(for: .chats).height
        }
        vm.noteComposerHeight(NotchMetrics.composerButton)
        XCTAssertEqual(vm.openContentSize(for: .chats).height + tray(NotchMetrics.composerButton), 450, "deleting lines gives the room back")
        vm.noteComposerHeight(10)
        XCTAssertEqual(vm.panelMaxHeight, 450 - tray(NotchMetrics.composerButton), "a one-line pill never counts for less than the composer row")
    }

    func testAShortScreenKeepsPanelAndTrayInHalfAndNeverGoesNegative() throws {
        let vm = try makeVM(height: 640, dock: 40)
        vm.homeBodyHeight = 100_000
        vm.noteComposerHeight(NotchMetrics.composerButton)
        let body = vm.openContentSize(for: .routines).height
        XCTAssertEqual(body, 320 - NotchMetrics.trayGap - NotchMetrics.composerButton)
        for tab in Self.tabs { XCTAssertLessThanOrEqual(vm.openContentSize(for: tab).height + NotchMetrics.trayGap + NotchMetrics.composerButton, 320, "\(tab)") }
        vm.noteComposerHeight(1_000)
        XCTAssertEqual(vm.panelMaxHeight, 0, "a tray taller than half the display leaves the panel nothing, never less")
        XCTAssertGreaterThanOrEqual(vm.openContentSize(for: .routines).height, 0)
    }

    func testResizingTheDisplayMidInteractionRetargetsThePanelAndItsTray() throws {
        let vm = try makeVM(height: 900)
        let window = NotchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        vm.attach(window: window)
        vm.homeBodyHeight = 100_000
        for (height, field) in [(900, 48), (640, 150), (2160, 48), (1117, 300), (900, 48)] as [(CGFloat, CGFloat)] {
            vm.noteComposerHeight(field)
            let display = geometry(height: height)
            vm.fit(frame: display.frame, visibleFrame: display.visible)
            XCTAssertEqual(vm.openContentSize(for: .chats).height + NotchMetrics.trayGap + max(field, NotchMetrics.composerButton), height / 2, "\(height) with a \(field) field")
            XCTAssertEqual(window.frame.height, vm.windowSize.height, accuracy: 0.5)
        }
    }

    func testOnboardingAndTheHistoryListStopAtTheCapToo() throws {
        for height in Self.heights {
            let vm = try makeVM(height: height)
            vm.isOnboarding = true
            XCTAssertLessThanOrEqual(vm.openContentSize(for: .chats).height, height / 2, "setup at \(height)")
            XCTAssertLessThanOrEqual(vm.openContentSize(for: .chats, chats: .list).height, height / 2, "list at \(height)")
        }
    }

    func testAShortDisplayCapsTheTabsBelowTheirOwnPreferredHeight() throws {
        let vm = try makeVM(height: 640)
        for tab in [NotchViewModel.Tab.routines, .connections, .settings] {
            XCTAssertEqual(vm.openContentSize(for: tab).height, 320, "\(tab) would want its 380 point minimum")
        }
    }

    func testTheDockBoundWinsWhenItIsTighterThanHalf() throws {
        let vm = try makeVM(height: 1000, dock: 400)
        let room = vm.visibleFrame.height - NotchMetrics.trayGap - vm.trayHeight - NotchMetrics.shadowPadding
        XCTAssertLessThan(room, 500)
        XCTAssertEqual(vm.panelMaxHeight, room)
        vm.homeBodyHeight = 100_000
        for tab in Self.tabs { XCTAssertLessThanOrEqual(vm.openContentSize(for: tab).height, room, "\(tab)") }
        XCTAssertGreaterThanOrEqual(vm.screenFrame.maxY - vm.panelMaxHeight - NotchMetrics.trayGap - vm.trayHeight - NotchMetrics.shadowPadding, vm.visibleFrame.minY, "the tray clears the Dock")
    }

    func testTheOpenListLeavesRoomAndNeverRaisesTheCap() throws {
        let vm = try makeVM(height: 900)
        let closed = vm.panelMaxHeight
        vm.setMentionOpen(true)
        XCTAssertLessThanOrEqual(vm.panelMaxHeight, closed)
        XCTAssertLessThanOrEqual(vm.panelMaxHeight, 450)
    }

    func testChangingDisplayMovesTheCapAndResizesTheWindow() throws {
        let vm = try makeVM(height: 900)
        let window = NotchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        vm.attach(window: window)
        vm.homeBodyHeight = 100_000
        var seen: [CGFloat] = []
        for height in [900, 2160, 1117, 640, 1440] as [CGFloat] {
            let display = geometry(height: height)
            vm.fit(frame: display.frame, visibleFrame: display.visible)
            XCTAssertEqual(vm.panelMaxHeight, height / 2)
            XCTAssertEqual(vm.openContentSize(for: .chats).height, height / 2)
            XCTAssertEqual(vm.currentOpenContentSize.height, height / 2)
            XCTAssertEqual(window.frame.height, vm.windowSize.height, accuracy: 0.5, "the native window follows the new display")
            seen.append(vm.windowSize.height)
        }
        XCTAssertEqual(Set(seen).count, seen.count, "each display gets a canvas of its own")
    }

    func testRefreshingForARealScreenUsesItsFullHeight() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        vm.fit(frame: geometry(height: 300).frame, visibleFrame: geometry(height: 300).visible)
        vm.refresh(for: screen)
        XCTAssertEqual(vm.screenFrame, screen.frame)
        XCTAssertLessThanOrEqual(vm.panelMaxHeight, screen.frame.height / 2)
        vm.homeBodyHeight = 100_000
        XCTAssertLessThanOrEqual(vm.openContentSize(for: .chats).height, screen.frame.height / 2)
        XCTAssertLessThanOrEqual(vm.openContentSize(for: .chats).height, screen.visibleFrame.height)
    }

    // MARK: Hosted panel

    private struct Rig {
        let vm: NotchViewModel
        let chat: ChatStore
        let window: NotchWindow
        let host: NotchHostingView<NotchView>
        let root: URL
    }

    private func makeRig(height: CGFloat) throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-cap-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let vm = try makeVM(height: height)
        let window = NotchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow], backing: .buffered, defer: false)
        let host = NotchHostingView(rootView: NotchView(vm: vm, core: chat.core, chat: chat, voice: nil))
        host.sizingOptions = []
        window.contentView = host
        window.isReleasedWhenClosed = false
        vm.attach(window: window)
        window.orderFrontRegardless()
        addTeardownBlock { vm.close(); window.orderOut(nil); try? FileManager.default.removeItem(at: root) }
        return Rig(vm: vm, chat: chat, window: window, host: host, root: root)
    }

    private func settle(_ rig: Rig, _ seconds: Double = 1.5) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end { rig.host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { (($0 as? NSScrollView).map { [$0] } ?? []) + scrollViews(in: $0) }
    }

    /// How far below the top of the panel an area reaches.
    private func depth(_ rect: CGRect, in host: NSView) -> CGFloat { host.isFlipped ? rect.maxY : host.bounds.height - rect.minY }

    /// The scroll areas in the panel body that hold more than they show, as (viewport, document) heights. The composer's own field sits in the tray under the panel and is left out.
    private func overflowing(_ rig: Rig) -> [(viewport: CGFloat, document: CGFloat)] {
        scrollViews(in: rig.host).compactMap { scroll in
            guard scroll.frame.width > 100, let document = scroll.documentView, !(document is NSTextView), !scroll.isHiddenOrHasHiddenAncestor else { return nil }
            let area = rig.host.convert(scroll.bounds, from: scroll)
            XCTAssertLessThanOrEqual(depth(area, in: rig.host), rig.vm.panelMaxHeight + 0.5, "a scroll area reaches past the cap")
            return document.frame.height > scroll.contentView.bounds.height + 1 ? (scroll.contentView.bounds.height, document.frame.height) : nil
        }
    }

    private func longReply(_ words: Int) -> String {
        (0..<(words / 40)).map { "Paragraph \($0) " + (0..<40).map { "word\(($0 * 7 + $0) % 97)" }.joined(separator: " ") + "." }.joined(separator: "\n\n")
    }

    func testEveryTabScrollsInsideACappedPanel() async throws {
        for height in [640.0, 900, 1117] as [CGFloat] {
            let rig = try makeRig(height: height)
            let cap = height / 2
            for index in 0..<30 {
                _ = try await rig.chat.core.routineStore.add(RoutineDraft(name: "Routine \(index)", prompt: "Read my calendar", schedule: .every(seconds: 3600), zone: "UTC", check: nil))
            }
            rig.vm.open(on: .chats)
            try await settle(rig, 1)
            for tab in [NotchViewModel.Tab.routines, .connections, .settings] {
                rig.vm.select(tab)
                try await settle(rig)
                XCTAssertLessThanOrEqual(rig.vm.currentOpenContentSize.height, cap, "\(tab) at \(height)")
                let scrolling = overflowing(rig)
                XCTAssertFalse(scrolling.isEmpty, "\(tab) at \(height) holds more than its \(cap) point panel shows, so it must scroll")
                for area in scrolling { XCTAssertLessThan(area.viewport, cap, "\(tab) viewport at \(height)") }
            }
            rig.vm.select(.chats, landing: .list)
            try await settle(rig)
            XCTAssertLessThanOrEqual(rig.vm.currentOpenContentSize.height, cap, "the list at \(height)")
            XCTAssertTrue(overflowing(rig).allSatisfy { $0.viewport < cap })
        }
    }

    func testALongChatFillsTheCapAndScrollsAndAStreamingReplyKeepsFollowing() async throws {
        for height in [640.0, 900, 1440] as [CGFloat] {
            let rig = try makeRig(height: height)
            let cap = height / 2 - NotchMetrics.trayGap - NotchMetrics.composerButton
            for index in 0..<3 {
                rig.chat.messages.append(.user(id: "u\(index)", content: [.text("question \(index)")]))
                rig.chat.messages.append(DisplayMessage(id: "a\(index)", role: .assistant, reply: Reply(text: longReply(200))))
            }
            rig.chat.messages.append(.user(id: "u-last", content: [.text("write a lot")]))
            rig.chat.messages.append(DisplayMessage(id: "a-last", role: .assistant))
            rig.vm.open(on: .chats)
            var reply = Reply()
            var heights: [CGFloat] = []
            for step in 1...12 {
                reply.apply(.textSnapshot(text: longReply(step * 120)))
                rig.chat.messages[rig.chat.messages.count - 1].reply = reply
                try await settle(rig, 0.4)
                heights.append(rig.vm.currentOpenContentSize.height)
            }
            try await settle(rig)
            XCTAssertEqual(heights.last, cap, "a long reply fills what the tray leaves of the cap and no more at \(height)")
            XCTAssertLessThanOrEqual(heights.max() ?? 0, cap)
            let capped = heights.drop { $0 < cap }
            XCTAssertTrue(capped.allSatisfy { $0 == cap }, "once at the cap the panel holds still while the reply streams, at \(height): \(heights)")
            let scroll = try XCTUnwrap(scrollViews(in: rig.host).first { $0.frame.width > 100 && ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height }, "the chat scrolls at \(height)")
            let document = try XCTUnwrap(scroll.documentView).frame.height
            XCTAssertGreaterThan(document, scroll.contentView.bounds.height)
            XCTAssertLessThan(scroll.contentView.bounds.height, cap)
            XCTAssertEqual(scroll.contentView.bounds.maxY, document, accuracy: 24, "the latest text stays in view at \(height)")
        }
    }

    func testHistoryListScrollsInsideTheCap() async throws {
        let rig = try makeRig(height: 640)
        let base = Date(timeIntervalSinceNow: -86_400 * 40)
        for index in 0..<40 {
            let id = try await rig.chat.sessions.createSideChat(title: "conversation \(index)", now: base.addingTimeInterval(Double(index) * 86_400))
            try await rig.chat.sessions.append(role: .user, content: [.text("conversation \(index)")], status: .complete, to: id)
        }
        rig.vm.open(on: .chats, landing: .list)
        try await settle(rig, 2)
        XCTAssertLessThanOrEqual(rig.vm.currentOpenContentSize.height, 320)
        let scrolling = overflowing(rig)
        XCTAssertFalse(scrolling.isEmpty, "forty days of conversations do not fit in the panel")
        for area in scrolling { XCTAssertLessThan(area.viewport, 320) }
    }
}
