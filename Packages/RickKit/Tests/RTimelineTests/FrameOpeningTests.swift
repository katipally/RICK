import Foundation
import Testing
@testable import RTimeline

private let installed: Set<String> = ["com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox", "com.apple.Safari", "com.apple.dt.Xcode", "com.tinyspeck.slackmacgap"]
private func action(_ bundleID: String, _ url: String? = nil) -> FrameOpening.Action {
    FrameOpening.action(bundleID: bundleID, url: url, isInstalled: installed.contains)
}

@Test(arguments: ["com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox", "com.apple.Safari"])
func aBrowserFrameOpensItsPageInThatSameBrowser(_ bundleID: String) {
    #expect(action(bundleID, "https://example.com/a?b=1") == .page(URL(string: "https://example.com/a?b=1")!, bundleID: bundleID))
}

@Test func aNativeFrameIsBroughtForwardEvenWhenItCarriesAWebAddress() {
    #expect(action("com.apple.dt.Xcode") == .launch(bundleID: "com.apple.dt.Xcode"))
    #expect(action("com.tinyspeck.slackmacgap", "https://app.slack.com/client") == .launch(bundleID: "com.tinyspeck.slackmacgap"))
}

@Test func aBrowserFrameWithNoPageIsBroughtForward() {
    #expect(action("com.google.Chrome") == .launch(bundleID: "com.google.Chrome"))
    #expect(action("com.google.Chrome", "file:///tmp/a.html") == .launch(bundleID: "com.google.Chrome"))
    #expect(action("com.google.Chrome", "javascript:alert(1)") == .launch(bundleID: "com.google.Chrome"))
}

@Test func anAppThatIsGoneFallsBackToTheDefaultBrowserOnlyForAPage() {
    #expect(action("com.brave.Browser", "https://example.com") == .defaultBrowser(URL(string: "https://example.com")!))
    #expect(action("com.removed.Editor", "http://example.com/x") == .defaultBrowser(URL(string: "http://example.com/x")!))
    #expect(action("com.removed.Editor") == .unavailable)
    #expect(action("com.brave.Browser", "mailto:a@b.c") == .unavailable)
    #expect(action("", "https://example.com") == .defaultBrowser(URL(string: "https://example.com")!))
}
