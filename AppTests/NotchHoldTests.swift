@testable import Rick
import AppKit
import os
import SwiftUI
import XCTest

@MainActor
final class NotchHoldTests: XCTestCase {
    private func makeVM() throws -> NotchViewModel { NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first)) }

    func testAHoldCountsWhileUpAndReleasesOnce() throws {
        let vm = try makeVM()
        XCTAssertFalse(vm.dialogOpen)
        let hold = vm.hold()
        XCTAssertTrue(vm.dialogOpen, "held during the presentation")
        hold.release()
        XCTAssertFalse(vm.dialogOpen, "released after")
        hold.release()
        XCTAssertFalse(vm.dialogOpen)
        let other = vm.hold()
        hold.release()
        XCTAssertTrue(vm.dialogOpen, "a second release of a finished hold never takes another's count")
        other.release()
        XCTAssertFalse(vm.dialogOpen)
    }

    func testHoldsNest() throws {
        let vm = try makeVM()
        let (first, second) = (vm.hold(), vm.hold())
        first.release()
        XCTAssertTrue(vm.dialogOpen)
        second.release()
        XCTAssertFalse(vm.dialogOpen)
    }

    func testInlineEditingCountsAsEditingForAutoClose() async throws {
        let vm = try makeVM()
        vm.open(on: .chats)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(vm.canAutoClose)
        XCTAssertFalse(vm.isEditingOverPanel)
        XCTAssertTrue(NotchAutoOpen.mayCollapse(isAutoOpened: false, isResponding: false, isSpeaking: false, approvalPending: false,
                                                pointerInside: false, hasDraft: false, isEditing: vm.isEditingOverPanel))
        let hold = vm.hold()
        XCTAssertTrue(vm.isEditingOverPanel)
        XCTAssertFalse(NotchAutoOpen.mayCollapse(isAutoOpened: false, isResponding: false, isSpeaking: false, approvalPending: false,
                                                 pointerInside: false, hasDraft: false, isEditing: vm.isEditingOverPanel),
                       "a rename or a new side chat typed in the list holds the panel against the pointer leaving")
        hold.release()
        XCTAssertFalse(vm.isEditingOverPanel)
    }

    private func makeWindow(for vm: NotchViewModel) -> NotchWindow {
        let window = NotchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        vm.attach(window: window)
        return window
    }

    func testThePanelTakesNoKeyWhileRickWorksInAnApp() throws {
        let window = makeWindow(for: try makeVM())
        let working = OSAllocatedUnfairLock(initialState: false)
        window.yieldsKeyboard = { working.withLock { $0 } }
        window.keyboardCaptureAllowed = true
        XCTAssertTrue(window.canBecomeKey)
        working.withLock { $0 = true }
        XCTAssertFalse(window.canBecomeKey, "the app Rick drives keeps the keyboard")
        working.withLock { $0 = false }
        XCTAssertTrue(window.canBecomeKey)
    }

    func testAPanelHoldLowersTheNotchBelowModalLevelAndRestoresIt() throws {
        let vm = try makeVM()
        let window = makeWindow(for: vm)
        XCTAssertEqual(window.level, NotchWindow.normalLevel)
        let hold = vm.hold(yielding: true)
        XCTAssertLessThan(window.level, .modalPanel, "an open or save panel sits at modal level and must not be covered")
        hold.release()
        XCTAssertEqual(window.level, NotchWindow.normalLevel)
        hold.release()
        XCTAssertEqual(window.level, NotchWindow.normalLevel, "a second release changes nothing")
    }

    func testOnlyTheLastPanelHoldRestoresTheLevel() throws {
        let vm = try makeVM()
        let window = makeWindow(for: vm)
        let (first, second) = (vm.hold(yielding: true), vm.hold(yielding: true))
        first.release()
        XCTAssertLessThan(window.level, NotchWindow.normalLevel)
        second.release()
        XCTAssertEqual(window.level, NotchWindow.normalLevel)
    }

    func testHoldsThatAttachToTheNotchLeaveItsLevelAlone() throws {
        let vm = try makeVM()
        let window = makeWindow(for: vm)
        let hold = vm.hold()
        XCTAssertTrue(vm.dialogOpen)
        XCTAssertEqual(window.level, NotchWindow.normalLevel, "a sheet, popover or confirmation is a child of the notch and already above it")
        hold.release()
    }

    func testASystemAgentPromptAndAPanelHoldEachKeepTheNotchDown() throws {
        let vm = try makeVM()
        let window = makeWindow(for: vm)
        window.yieldsToAgent = true
        let hold = vm.hold(yielding: true)
        hold.release()
        XCTAssertLessThan(window.level, NotchWindow.normalLevel, "the agent's prompt is still up")
        window.yieldsToAgent = false
        XCTAssertEqual(window.level, NotchWindow.normalLevel)
    }

    func testTheAttachCardHoldsThroughTheModelThatOwnsIt() throws {
        let vm = try makeVM()
        XCTAssertTrue(vm.attachCard.notch === vm, "the file picker holds the panel open and lowers it like every other panel")
    }

    private struct Probe: View {
        let shown: Bool
        var body: some View { Color.clear.holdsNotchOpen(shown) }
    }

    func testTheModifierHoldsWhilePresentedAndLetsGoWhenItIsNot() async throws {
        let vm = try makeVM()
        let host = NSHostingView(rootView: Probe(shown: true).environment(\.notchHost, vm))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await eventually { vm.dialogOpen }
        host.rootView = Probe(shown: false).environment(\.notchHost, vm)
        host.layoutSubtreeIfNeeded()
        try await eventually { !vm.dialogOpen }
        host.rootView = Probe(shown: true).environment(\.notchHost, vm)
        host.layoutSubtreeIfNeeded()
        try await eventually { vm.dialogOpen }
        window.contentView = nil
        try await eventually { !vm.dialogOpen }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testTheModelIsReleasedOnceItsWindowAndViewAreGone() throws {
        weak var released: NotchViewModel?
        autoreleasepool {
            let vm = try! makeVM()
            released = vm
            vm.bindKeys(NotchKeys(core: nil, chat: nil, voice: nil))
            let view = NotchView(vm: vm, core: nil, chat: nil, voice: nil)
            _ = view
            vm.escape()
        }
        XCTAssertNil(released, "the escape binding holds the model weakly, so a removed display frees it")
    }

    func testEscapeClosesAnOpenPanelThatHasNothingToCancel() throws {
        let vm = try makeVM()
        vm.bindKeys(NotchKeys(core: nil, chat: nil, voice: nil))
        vm.open(on: .chats)
        vm.escape()
        XCTAssertEqual(vm.state, .closed)
    }

    func testPointerAimingFollowsIntentAndNotDrift() {
        let zone = CGRect(x: 100, y: 100, width: 200, height: 100)
        XCTAssertTrue(NotchScreenManager.isAiming(toward: zone, from: CGPoint(x: 200, y: 400), to: CGPoint(x: 200, y: 350)), "heading straight at it")
        XCTAssertFalse(NotchScreenManager.isAiming(toward: zone, from: CGPoint(x: 200, y: 350), to: CGPoint(x: 200, y: 400)), "moving away")
        XCTAssertFalse(NotchScreenManager.isAiming(toward: zone, from: CGPoint(x: 200, y: 400), to: CGPoint(x: 200, y: 399.8)), "too small a step to be intent")
        XCTAssertFalse(NotchScreenManager.isAiming(toward: zone, from: CGPoint(x: 500, y: 150), to: CGPoint(x: 500, y: 300)), "sliding past it, not toward it")
        XCTAssertFalse(NotchScreenManager.isAiming(toward: zone, from: CGPoint(x: 200, y: 400), to: CGPoint(x: 200, y: 400)), "stationary")
    }

    func testCloseZoneCoversBodyAndTrayWithMargin() throws {
        let vm = try makeVM()
        vm.open(on: .chats)
        let zone = NotchScreenManager.closeZone(vm)
        let body = vm.visibleRect(open: true), tray = vm.trayRect(open: true)
        XCTAssertTrue(zone.contains(CGPoint(x: body.midX, y: body.midY)))
        XCTAssertTrue(zone.contains(CGPoint(x: tray.midX, y: tray.midY)), "moving onto the composer never reads as leaving")
        XCTAssertTrue(zone.contains(CGPoint(x: body.minX - 40, y: body.midY)), "small overshoots stay inside")
        XCTAssertFalse(zone.contains(CGPoint(x: body.minX - 200, y: body.midY)))
    }

    func testAnOpenPanelWaitsOutItsGraceBeforeItMayAutoClose() throws {
        let vm = try makeVM()
        vm.open(on: .chats)
        XCTAssertFalse(vm.canAutoClose, "just opened")
        vm.close()
        XCTAssertFalse(vm.canAutoClose, "closed")
    }
}
