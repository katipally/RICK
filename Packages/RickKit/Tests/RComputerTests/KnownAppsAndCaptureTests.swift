import CoreGraphics
import Foundation
import RChat
import Testing
@testable import RComputer

@Suite struct KnownAppsAndCaptureTests {
    @Test func browsersKeepTheOldDemoListAndAddTheChromiumRickLaunches() {
        let old = ["com.apple.safari", "com.google.chrome", "company.thebrowser.browser", "com.microsoft.edgemac", "com.brave.browser",
                   "org.mozilla.firefox", "com.operasoftware.opera", "com.vivaldi.vivaldi", "com.apple.safaritechnologypreview"]
        #expect(KnownApps.browsers.isSuperset(of: old))
        #expect(KnownApps.browsers.subtracting(old) == ["org.chromium.chromium"])
        #expect(DemoAX.isBrowser("com.Google.Chrome") && !DemoAX.isBrowser("com.apple.TextEdit"))
    }

    @Test func launchableChromiumKeepsItsOrderAndCase() {
        #expect(KnownApps.launchableChromium == ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "org.chromium.Chromium"])
    }

    @Test func terminalsCoverBothOldListsAndShellAppsAddScriptRunners() {
        let typed = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "dev.warp.Warp-Stable", "com.github.wez.wezterm", "co.zeit.hyper"]
        let shell = ["com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "co.zeit.hyper",
                     "com.github.wez.wezterm", "com.raphaelamorim.rio", "org.tabby", "com.apple.scripteditor2", "com.apple.automator"]
        let isTerminal = { (id: String) in KnownApps.terminals.contains(id.lowercased()) }
        #expect(typed.allSatisfy(isTerminal))
        #expect((shell + typed).allSatisfy(ComputerSafety.isShellApp))
        #expect(ComputerSafety.isShellApp("dev.warp.Warp") && !isTerminal("com.apple.scripteditor2") && !isTerminal("com.apple.TextEdit"))
    }

    @Test func finderAndDockIDsAreTheSystemOnes() {
        #expect(KnownApps.finder == "com.apple.finder" && KnownApps.dock == "com.apple.dock")
    }

    @Test func builtInSensitiveAppsStillCoverPasswordManagersAndTheLoginWindow() {
        for id in ["com.apple.loginwindow", "com.1password.1password", "org.keepassxc.keepassxc", "com.apple.passwords"] {
            #expect(SensitiveAppList.builtIn.contains(id) && SensitiveAppList().covers(bundleID: id.uppercased(), name: ""))
        }
    }

    @Test func nativeCaptureIsCappedByPixelCountKeepingTheAspect() {
        let huge = WindowCapture.capped(CGSize(width: 12_000, height: 6_000))
        #expect(Int(huge.width * huge.height) <= WindowCapture.maxCapturePixels)
        #expect(abs(huge.width / huge.height - 2) < 0.01)
        #expect(WindowCapture.capped(CGSize(width: 3_000, height: 2_000)) == CGSize(width: 3_000, height: 2_000))
        #expect(WindowCapture.capped(CGSize(width: 0.2, height: 5)) == CGSize(width: 1, height: 5))
    }

    @Test func aHungCallTimesOutSoftlyAndItsLateResultIsDropped() async throws {
        let finished = Locked(false)
        await #expect(throws: SoftFailure.self) {
            try await timeboxed(.milliseconds(50), message: "late") { () -> Int in
                try await Task.sleep(for: .milliseconds(300))
                finished.set(true)
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(finished.value == false)
    }

    @Test func aPromptCallReturnsItsValue() async throws {
        #expect(try await timeboxed(.seconds(5), message: "late") { 7 } == 7)
    }
}

private final class Locked: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool { lock.withLock { stored } }
    func set(_ value: Bool) { lock.withLock { stored = value } }
}
