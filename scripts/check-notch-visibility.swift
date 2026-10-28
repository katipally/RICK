import Foundation
import CoreGraphics

/// Run with the production policy, without launching Rick or changing displays:
/// swiftc App/Notch/NotchVisibilityPolicy.swift scripts/check-notch-visibility.swift -o /tmp/rick-visibility-check
/// /tmp/rick-visibility-check
@main
enum VisibilityChecks {
    static func main() {
        typealias Window = NotchVisibilityPolicy.Window
        let ownPID: Int32 = 99
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let right = CGRect(x: 2560, y: 0, width: 1920, height: 1080)
        let aboveLeft = CGRect(x: -1920, y: 1440, width: 1920, height: 1080)
        var checks = 0

        func notch(on screen: CGRect) -> CGRect {
            NotchVisibilityPolicy.quartzFrame(
                CGRect(x: screen.midX - 92.5, y: screen.maxY - 30, width: 185, height: 30),
                primaryScreenTop: main.maxY)
        }
        func window(_ frame: CGRect, layer: Int = 0, pid: Int32 = 42, alpha: Double = 1) -> Window {
            Window(bounds: frame, layer: layer, ownerPID: pid, alpha: alpha)
        }
        func expect(_ value: Bool, _ message: String) {
            precondition(value, message)
            checks += 1
        }
        func compact(on screen: CGRect = main, windows: [Window], physical: Bool = false, external: Bool = true, fullscreen: Bool = true) -> Bool {
            NotchVisibilityPolicy.shouldCompact(isExternalDisplay: external, hasPhysicalNotch: physical, hasFullscreenPresentation: fullscreen,
                                               screenFrame: NotchVisibilityPolicy.quartzFrame(screen, primaryScreenTop: main.maxY),
                                               windows: windows, ownPID: ownPID)
        }

        let fullMain = window(NotchVisibilityPolicy.quartzFrame(main, primaryScreenTop: main.maxY))
        let fullRight = window(NotchVisibilityPolicy.quartzFrame(right, primaryScreenTop: main.maxY))
        let fullAboveLeft = window(NotchVisibilityPolicy.quartzFrame(aboveLeft, primaryScreenTop: main.maxY))
        expect(compact(windows: [fullMain]), "Fullscreen must compact the resting virtual notch")
        expect(!compact(windows: [fullMain], physical: true), "Physical notch behavior must remain unchanged")
        expect(!compact(windows: [fullMain], external: false), "Built-in displays without a notch must also retain normal mode")
        expect(!compact(windows: [fullMain], fullscreen: false),
               "A fullscreen-sized ordinary desktop window must not compact Rick")
        expect(!compact(windows: []), "Unobstructed desktop must show the resting notch")
        expect(!compact(windows: [window(fullMain.bounds, pid: ownPID)]), "Rick must not detect its own panels")
        expect(!compact(windows: [window(fullMain.bounds, alpha: 0)]), "Transparent windows must not compact Rick")
        expect(!compact(windows: [window(fullMain.bounds, layer: -1)]), "Desktop layers aren't application content")
        expect(!compact(windows: [window(fullMain.bounds, layer: 24)]), "Menu bars aren't application content")
        expect(!compact(windows: [window(CGRect(x: 0, y: 30, width: 2560, height: 1000))]),
               "Windows starting below the notch must not compact it")
        expect(!compact(windows: [window(CGRect(x: 0, y: 29, width: 2560, height: 1000))]),
               "An ordinary overlap must retain normal mode")
        expect(!compact(windows: [window(CGRect(x: 0, y: 0, width: 2560, height: 1000))]),
               "A window touching the top but not filling the display isn't fullscreen")
        expect(!compact(windows: [window(CGRect(x: 0, y: 25, width: 2560, height: 1370))]),
               "Maximized desktop windows must retain normal mode")
        expect(!compact(windows: [window(CGRect(x: 0, y: 0, width: 1280, height: 1440))]),
               "One narrow window must not make an entire display fullscreen")
        expect(!compact(windows: [window(CGRect(x: -100, y: 0, width: 2760, height: 1440))]),
               "A window spanning past display edges must not be treated as fullscreen")
        expect(compact(on: right, windows: [fullRight]), "Offset external display must compact independently")
        expect(!compact(windows: [fullRight]), "Fullscreen on a different display must not compact this notch")
        expect(compact(on: aboveLeft, windows: [fullAboveLeft]), "Negative/above display coordinates must work")
        expect(!compact(on: right, windows: [fullAboveLeft]), "Above/left display must not affect the right display")
        expect(compact(windows: [window(CGRect(x: 0, y: 0, width: 1280, height: 1440)),
                                window(CGRect(x: 1280, y: 0, width: 1280, height: 1440))]),
               "Split fullscreen content must compact at the shared center edge")
        expect(compact(windows: [window(CGRect(x: 0, y: 0, width: 1279, height: 1440)),
                                window(CGRect(x: 1281, y: 0, width: 1279, height: 1440))]),
               "A narrow native split-view divider must be allowed")
        expect(!compact(windows: [window(CGRect(x: 0, y: 0, width: 1200, height: 1440)),
                                 window(CGRect(x: 1300, y: 0, width: 1260, height: 1440))]),
               "An uncovered desktop gap must not be classified as fullscreen")
        expect(notch(on: main).minY == 0 && notch(on: aboveLeft).minY == -1080,
               "AppKit to Quartz conversion must retain point coordinates")
        print("Passed \(checks) notch visibility checks")
    }
}
