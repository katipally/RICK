import Foundation
import Testing
@testable import RComputer

@Test func lazyWebAppsAreRecognisedByTheFrameworksTheyShip() {
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Electron Framework.framework", "Squirrel.framework"]))
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Google Chrome Framework.framework"]))
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Chromium Embedded Framework.framework"]))
    #expect(SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["libcef.dylib"]))
    #expect(!SystemComputerBackend.hasLazyWebAccessibility(frameworks: ["Sparkle.framework", "WebKit.framework"]) && !SystemComputerBackend.hasLazyWebAccessibility(frameworks: []))
}

@Test func theCurrentProcessHasAStartStampAndADeadOneHasNone() {
    let own = WebEnablement.startStamp(pid: ProcessInfo.processInfo.processIdentifier)
    #expect(own != nil && own == WebEnablement.startStamp(pid: ProcessInfo.processInfo.processIdentifier))
    #expect(WebEnablement.startStamp(pid: 0x7FFF_FFF0) == nil)
}
