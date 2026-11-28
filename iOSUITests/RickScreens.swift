import XCTest

/// Walks every screen of the phone app and saves a screenshot of each. The app runs without sync, so no account is needed.
/// Set `TEST_RUNNER_RICK_SHOTS` to a folder to also write the images there, and `TEST_RUNNER_RICK_SUFFIX` to tell runs apart.
@MainActor
final class RickScreens: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-RickSync", "off"]
    }

    private func launch(firstRun: Bool = false, extra: [String] = []) {
        app.launchArguments = ["-RickSync", "off"] + (firstRun ? ["-RickResetFirstRun", "YES"] : []) + extra
        app.launch()
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["RICK_SHOTS"] else { return }
        let suffix = environment["RICK_SUFFIX"].map { "-" + $0 } ?? ""
        try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + suffix + ".png"))
    }

    private func openHome(extra: [String] = []) {
        launch(extra: extra)
        XCTAssertTrue(app.buttons["Rick menu"].waitForExistence(timeout: 20))
    }

    func testFirstRunShowsOnceAndDismisses() {
        launch(firstRun: true)
        let start = app.buttons["Start chatting"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        shot("first-run")
        start.tap()
        XCTAssertTrue(app.buttons["Rick menu"].waitForExistence(timeout: 5))
        XCTAssertFalse(start.exists)
        app.terminate()
        launch()
        XCTAssertTrue(app.buttons["Rick menu"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Start chatting"].exists)
    }

    func testHome() {
        openHome()
        shot("home")
    }

    func testHomeInLandscape() {
        openHome()
        XCUIDevice.shared.orientation = .landscapeLeft
        let menu = app.buttons["Rick menu"]
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: menu)], timeout: 5)
        shot("home-landscape")
        XCUIDevice.shared.orientation = .portrait
    }

    func testThreadShowsTimestampSeparators() {
        openHome()
        let separator = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Today'")).firstMatch
        for _ in 0..<6 where !separator.isHittable { app.swipeDown() }
        XCTAssertTrue(separator.isHittable)
        shot("thread-top")
    }

    /// With `TEST_RUNNER_RICK_HOLD` set to seconds, the app stays open at the end so its footprint can be read from the host.
    func testLongThreadScrollsUpAndBack() {
        openHome()
        for _ in 0..<20 { app.swipeDown(velocity: .fast) }
        for _ in 0..<20 { app.swipeUp(velocity: .fast) }
        XCTAssertTrue(app.buttons["Rick menu"].isHittable)
        if let hold = ProcessInfo.processInfo.environment["RICK_HOLD"].flatMap(TimeInterval.init) { Thread.sleep(forTimeInterval: hold) }
    }

    /// Layout only: the strings stay English, the direction is right to left.
    func testHomeRightToLeft() {
        openHome(extra: ["-AppleLanguages", "(ar)", "-AppleLocale", "ar", "-NSForceRightToLeftWritingDirection", "YES"])
        shot("home-rtl")
        app.buttons["Rick menu"].tap()
        XCTAssertTrue(menuRow("Routines").waitForExistence(timeout: 5))
        shot("menu-rtl")
    }

    func testResolvedApprovalStaysInThread() throws {
        openHome()
        let record = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Allowed once'")).firstMatch
        let header = app.buttons["statusCapsule"]
        for _ in 0..<6 where !(record.isHittable && record.frame.minY >= header.frame.maxY) { app.swipeDown() }
        try XCTSkipUnless(record.isHittable, "needs an approval answered long ago in the data (scripts/ios-seed.sh resolved)")
        shot("home-resolved")
        record.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        shot("approval-resolved-sheet")
    }

    func testHeaderMenu() {
        openHome()
        app.buttons["Rick menu"].tap()
        XCTAssertTrue(menuRow("Routines").waitForExistence(timeout: 5))
        shot("menu")
    }

    func testSidebar() {
        openHome()
        app.buttons["Open sidebar"].tap()
        XCTAssertTrue(app.buttons["Close sidebar"].waitForExistence(timeout: 5))
        shot("sidebar")
    }

    func testYourMacSheet() {
        openHome()
        app.buttons["statusCapsule"].tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        shot("your-mac")
    }

    /// The app runs without a direct link here, so the entry says why it cannot open. When a link is up, the viewer opens and says it is connecting.
    func testYourMacOffersViewScreen() {
        openHome()
        app.buttons["statusCapsule"].tap()
        let entry = app.buttons["View screen"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        guard entry.isEnabled else {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'reachable'")).firstMatch.exists)
            shot("your-mac-view-screen-unreachable")
            return
        }
        entry.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Connecting' OR label BEGINSWITH 'Not reachable' OR label BEGINSWITH 'Live'")).firstMatch.waitForExistence(timeout: 5))
        shot("viewer")
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Rick menu"].waitForExistence(timeout: 5))
    }

    func testRoutinesAndRoutineSheet() {
        openHome()
        openFromMenu("Routines")
        shot("routines")
        let row = app.staticTexts["Morning brief"]
        guard row.exists else { return }
        row.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        shot("routine-sheet")
    }

    func testMemory() {
        openHome()
        openFromMenu("Memory")
        shot("memory")
        let lessons = app.staticTexts["Lessons"]
        for _ in 0..<4 where !lessons.isHittable { app.swipeUp() }
        guard lessons.isHittable else { return }
        lessons.tap()
        XCTAssertTrue(app.navigationBars["Lessons"].waitForExistence(timeout: 5))
        shot("memory-lessons")
    }

    func testSettings() {
        openHome()
        app.buttons["Open sidebar"].tap()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        shot("settings")
    }

    func testApprovalSheet() throws {
        openHome()
        let review = app.buttons["Review"]
        try XCTSkipUnless(review.waitForExistence(timeout: 5), "needs a pending approval in the data")
        review.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        shot("approval-sheet")
    }

    func testMacWorkSheet() throws {
        openHome()
        let title = app.buttons["Invoice summary for October"]
        try XCTSkipUnless(title.waitForExistence(timeout: 5), "needs a Mac task linked to the main thread")
        title.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        shot("mac-work-sheet")
    }

    private func send(_ text: String) {
        let input = app.textViews.firstMatch
        input.tap()
        input.typeText(text)
        app.buttons["chat.send"].tap()
    }

    func testSendWithoutKeyFailsClearly() {
        openHome()
        send("Hello")
        let reason = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'model' OR label CONTAINS[c] 'key'")).firstMatch
        _ = reason.waitForExistence(timeout: 20)
        shot("send-without-key")
        XCTAssertTrue(reason.exists)
    }

    func testOpenSettingsStaysOnTheNewestFailedReplyAfterRelaunch() {
        openHome()
        send("Hello")
        let openSettings = app.buttons["Open Settings"]
        XCTAssertTrue(openSettings.waitForExistence(timeout: 20))
        app.terminate()
        openHome()
        XCTAssertTrue(openSettings.waitForExistence(timeout: 20))
        shot("open-settings-after-relaunch")
        let reasons = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'model' OR label CONTAINS[c] 'key'"))
        let before = reasons.count
        send("Again")
        let second = NSPredicate { _, _ in reasons.count > before }
        wait(for: [XCTNSPredicateExpectation(predicate: second, object: nil)], timeout: 20)
        XCTAssertEqual(app.buttons.matching(identifier: "Open Settings").count, 1)
    }

    func testAttachMenu() {
        openHome()
        app.buttons["chat.attach"].tap()
        XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
        shot("attach-menu")
    }

    func testModelPickerAndKeyEntry() {
        openHome()
        app.buttons["Open sidebar"].tap()
        app.buttons["Settings"].tap()
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Choose'")).firstMatch.tap()
        let company = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Anthropic'")).firstMatch
        _ = company.waitForExistence(timeout: 5)
        shot("model-menu")
        if let folder = ProcessInfo.processInfo.environment["RICK_SHOTS"] { try? app.debugDescription.write(toFile: folder + "/dump-menu.txt", atomically: true, encoding: .utf8) }
        XCTAssertTrue(company.exists)
        company.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'claude'")).firstMatch.tap()
        app.buttons["Add key"].tap()
        XCTAssertTrue(app.secureTextFields["Key"].waitForExistence(timeout: 5))
        shot("key-entry")
    }

    func testAppearanceAndAccentChangeTheApp() {
        openHome()
        app.buttons["Open sidebar"].tap()
        app.buttons["Settings"].tap()
        app.buttons["Dark"].tap()
        app.buttons["Green"].tap()
        shot("settings-dark-green")
        app.buttons["System"].tap()
        app.buttons["Blue"].tap()
    }

    private func menuRow(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    private func openFromMenu(_ title: String) {
        app.buttons["Rick menu"].tap()
        menuRow(title).tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
    }
}
