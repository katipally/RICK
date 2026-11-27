@testable import Rick
import AppKit
import CoreGraphics
import RHome
import XCTest

/// Where a closed notch rests on each kind of display, and which displays show one.
final class NotchRestingTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let menuBar: CGFloat = 24
    private let ownPID: Int32 = 1

    private func compact(notch: Bool = false, strip: CGFloat, fullscreen: Bool = false, windows: [NotchVisibilityPolicy.Window] = [], frame: CGRect? = nil) -> Bool {
        NotchVisibilityPolicy.shouldCompact(hasPhysicalNotch: notch, menuBarStrip: strip, hasFullscreenPresentation: fullscreen,
                                            screenFrame: frame ?? screen, windows: windows, ownPID: ownPID)
    }

    private func window(_ bounds: CGRect, pid: Int32 = 2) -> NotchVisibilityPolicy.Window { .init(bounds: bounds, layer: 0, ownerPID: pid, alpha: 1) }

    func testACameraNotchAlwaysRestsOnTheHousing() {
        XCTAssertFalse(compact(notch: true, strip: 38), "menu bar shown")
        XCTAssertFalse(compact(notch: true, strip: 0), "menu bar auto-hidden")
        XCTAssertFalse(compact(notch: true, strip: 0, fullscreen: true, windows: [window(screen)]), "fullscreen app")
    }

    func testADisplayWithAMenuBarStripRestsAsANotchInIt() {
        XCTAssertFalse(compact(strip: menuBar))
        XCTAssertFalse(compact(strip: NotchVisibilityPolicy.minMenuBarStrip), "the shortest strip a notch still fits")
    }

    func testNoStripRestsAsTheHandle() {
        XCTAssertTrue(compact(strip: 0), "auto-hidden menu bar, or a second display the menu bar is not on")
        XCTAssertTrue(compact(strip: 1), "the sliver an auto-hidden menu bar can leave")
        XCTAssertTrue(compact(strip: 0, frame: CGRect(x: 1728, y: -200, width: 2560, height: 1440)), "a display beside and below the main one")
    }

    func testANonNotchedDisplayInFullscreenRestsAsTheHandleBuiltInOrNot() {
        XCTAssertTrue(compact(strip: 0, fullscreen: true), "the fullscreen Space hides the strip")
        XCTAssertTrue(compact(strip: menuBar, fullscreen: true, windows: [window(screen)]), "the strip is still reported but content covers the display")
        let halves = [window(CGRect(x: 0, y: 0, width: 864, height: 1117)), window(CGRect(x: 864, y: 0, width: 864, height: 1117))]
        XCTAssertTrue(compact(strip: menuBar, fullscreen: true, windows: halves), "split view")
    }

    func testAMaximizedWindowOrRicksOwnDoNotCountAsFullscreen() {
        XCTAssertFalse(compact(strip: menuBar, fullscreen: true, windows: [window(CGRect(x: 0, y: menuBar, width: 1728, height: 1117 - menuBar))]))
        XCTAssertFalse(compact(strip: menuBar, fullscreen: true, windows: [window(screen, pid: ownPID)]))
        XCTAssertFalse(compact(strip: menuBar, fullscreen: false, windows: [window(screen)]), "no fullscreen presentation")
    }

    func testAnEmptyFrameNeverCompacts() {
        XCTAssertFalse(compact(strip: 0, frame: .zero))
    }

    func testShowOnPicksTheDisplays() {
        let (builtIn, external, other): (CGDirectDisplayID, CGDirectDisplayID, CGDirectDisplayID) = (1, 2, 3)
        for id in [builtIn, external, other] {
            XCTAssertTrue(NotchVisibilityPolicy.shows(id, choice: .all, notched: [builtIn], main: external, active: nil))
        }
        XCTAssertTrue(NotchVisibilityPolicy.shows(builtIn, choice: .notchOrMain, notched: [builtIn], main: external, active: nil))
        XCTAssertFalse(NotchVisibilityPolicy.shows(external, choice: .notchOrMain, notched: [builtIn], main: external, active: nil))
        XCTAssertTrue(NotchVisibilityPolicy.shows(external, choice: .notchOrMain, notched: [], main: external, active: nil), "no notch anywhere: the main display")
        XCTAssertFalse(NotchVisibilityPolicy.shows(other, choice: .notchOrMain, notched: [], main: external, active: nil))
        XCTAssertTrue(NotchVisibilityPolicy.shows(other, choice: .active, notched: [builtIn], main: external, active: other))
        XCTAssertFalse(NotchVisibilityPolicy.shows(builtIn, choice: .active, notched: [builtIn], main: external, active: other))
        XCTAssertTrue(NotchVisibilityPolicy.shows(external, choice: .active, notched: [builtIn], main: external, active: nil), "no front window known: the main display")
    }

    func testTheNotchSettingsDefaultToTodaysBehaviorAndRoundTrip() throws {
        let start = try RickSettings.decode(Data("{}".utf8))
        XCTAssertEqual(start.notchDisplays, .all)
        XCTAssertTrue(start.notchHoverOpens)
        XCTAssertNil(start.summonShortcut)
        var changed = start
        changed.notchDisplays = .active
        changed.notchHoverOpens = false
        changed.summonShortcut = HotKeySetting(keyCode: 49, modifiers: 2048, key: "Space")
        XCTAssertEqual(try RickSettings.decode(changed.encoded()), changed)
        XCTAssertEqual(try RickSettings.decode(Data(#"{"notch_displays": "nowhere"}"#.utf8)).notchDisplays, .all, "an unknown choice keeps the default")
    }

    @MainActor
    func testAHandleGrowsItsWindowWhileAPillIsOutAndShrinksBackAfter() async throws {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        try XCTSkipIf(vm.hasPhysicalNotch, "a camera notch never rests as the handle")
        if !vm.isCompactResting {
            vm.setCompactResting(true)
            _ = await vm.settledOpen()
        }
        XCTAssertEqual(vm.windowSize, NotchVisibilityPolicy.compactHandleSize, "nothing out: the window is the handle")
        vm.setPillOut(true)
        XCTAssertGreaterThan(vm.windowSize.height, vm.restingSize.height + NotchMetrics.dropGap + vm.trayHeight, "room for the pill, an approval among them, under the handle")
        vm.setPillOut(false)
        XCTAssertEqual(vm.windowSize, NotchVisibilityPolicy.compactHandleSize, "home again: back to the handle")
    }
}
