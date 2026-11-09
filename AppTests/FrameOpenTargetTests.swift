import RTimeline
import XCTest
@testable import Rick

final class FrameOpenTargetTests: XCTestCase {
    private let installed: Set<String> = ["com.google.Chrome", "company.thebrowser.Browser", "com.apple.dt.Xcode"]

    private func target(_ bundleID: String, _ name: String, _ url: String? = nil) -> OpenTarget? {
        OpenTarget.make(bundleID: bundleID, appName: name, url: url, isInstalled: installed.contains)
    }

    func testABrowserFrameOpensItsPageInThatBrowserAndTheLabelNamesIt() throws {
        let chrome = try XCTUnwrap(target("com.google.Chrome", "Google Chrome", "https://example.com/a"))
        XCTAssertEqual(chrome.action, .page(URL(string: "https://example.com/a")!, bundleID: "com.google.Chrome"))
        XCTAssertEqual(chrome.title, "Open in Google Chrome")
        XCTAssertEqual(chrome.bundleID, "com.google.Chrome")
        let arc = try XCTUnwrap(target("company.thebrowser.Browser", "Arc", "https://example.com"))
        XCTAssertEqual(arc.action, .page(URL(string: "https://example.com")!, bundleID: "company.thebrowser.Browser"))
        XCTAssertEqual(arc.title, "Open in Arc")
    }

    func testANativeAppFrameLaunchesThatApp() throws {
        let xcode = try XCTUnwrap(target("com.apple.dt.Xcode", "Xcode"))
        XCTAssertEqual(xcode.action, .launch(bundleID: "com.apple.dt.Xcode"))
        XCTAssertEqual(xcode.title, "Open in Xcode")
    }

    func testAnAppThatIsGoneFallsBackToTheDefaultBrowserAndSaysSo() throws {
        let gone = try XCTUnwrap(target("com.brave.Browser", "Brave", "https://example.com"))
        XCTAssertEqual(gone.action, .defaultBrowser(URL(string: "https://example.com")!))
        XCTAssertEqual(gone.title, "Open in default browser (Brave is not installed)")
        XCTAssertNil(gone.bundleID)
        XCTAssertNil(target("com.removed.Editor", "Editor"))
    }

    func testASiteIsLabelledOnlyForABrowserPage() {
        XCTAssertEqual(TimelineIcons.SiteRequest(bundleID: "com.google.Chrome", appName: "Chrome", windowTitle: "Docs", url: "https://docs.example.com/x")?.host, "docs.example.com")
        XCTAssertNil(TimelineIcons.SiteRequest(bundleID: "com.google.Chrome", appName: "Chrome", windowTitle: "Dev", url: "http://localhost:3000"))
        XCTAssertNil(TimelineIcons.SiteRequest(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "General", url: "https://app.slack.com/client"))
        XCTAssertNil(TimelineIcons.SiteRequest(bundleID: "com.google.Chrome", appName: "Chrome", windowTitle: "New Tab", url: nil))
    }

    @MainActor func testAnUnknownAppGetsTheGenericIconAndEachAppIsFoundOnce() {
        let icons = TimelineIcons(favicons: FaviconStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), policy: { FaviconPolicy(settings: .init(), ownBundleID: nil) })
        let unknown = icons.app("com.example.not-installed")
        XCTAssertGreaterThan(unknown.size.width, 0)
        XCTAssertTrue(icons.app("com.example.not-installed") === unknown)
        XCTAssertTrue(icons.app("") === icons.app(""))
    }
}
