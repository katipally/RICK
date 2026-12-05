import UIKit
import XCTest

/// Walks every screen of the phone app and saves a screenshot of each. The app runs without sync, so no account is needed.
/// Set `TEST_RUNNER_RICK_SHOTS` to a folder to also write the images there, and `TEST_RUNNER_RICK_SUFFIX` to tell runs apart.
@MainActor
final class RickScreens: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-RickSync", "off"]
    }

    /// Setup opens by itself while Rick has no model, so every run but the setup test marks it finished up front.
    private func launch(firstRun: Bool = false, keepSetupState: Bool = false, extra: [String] = []) {
        let setup = firstRun ? ["-RickResetFirstRun", "YES"] : keepSetupState ? [] : ["-rick.setupCompleted", "YES"]
        app.launchArguments = ["-RickSync", "off"] + setup + extra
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
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Meet Rick"].exists)
        shot("first-run")
        next.tap()
        let skip = app.buttons["Skip for now"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        XCTAssertTrue(app.staticTexts["Your Mac"].waitForExistence(timeout: 5))
        next.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(app.buttons["Rick menu"].waitForExistence(timeout: 5))
        XCTAssertFalse(done.exists)
        app.terminate()
        launch(keepSetupState: true)
        XCTAssertTrue(app.buttons["Rick menu"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Meet Rick"].exists)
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
        let separator = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Today' OR label BEGINSWITH 'Yesterday'")).firstMatch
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
        XCTAssertTrue(menuRow("Activity").waitForExistence(timeout: 5))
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

    /// The panel holds exactly three rows; Approvals, Lessons, What Rick can see and Your Mac are reached from inside them and from the header.
    func testHeaderMenu() {
        openHome()
        app.buttons["Rick menu"].tap()
        XCTAssertTrue(menuRow("Activity").waitForExistence(timeout: 5))
        XCTAssertTrue(menuRow("Memory").exists)
        XCTAssertTrue(menuRow("Settings").exists)
        for gone in ["Routines", "Lessons", "Approvals", "What Rick can see"] { XCTAssertFalse(menuRow(gone).exists, gone) }
        shot("menu")
    }

    func testSidebar() {
        openHome()
        app.buttons["Open chats"].tap()
        XCTAssertTrue(app.buttons["Close chats"].waitForExistence(timeout: 5))
        shot("sidebar")
    }

    func testYourMacSheet() {
        openHome()
        app.descendants(matching: .any)["statusPill"].tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        shot("your-mac")
    }

    /// The app runs without a direct link here, so the entry says why it cannot open. When a link is up, the viewer opens and says it is connecting.
    func testYourMacOffersViewScreen() {
        openHome()
        app.descendants(matching: .any)["statusPill"].tap()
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

    func testActivity() {
        openHome()
        openFromMenu("Activity")
        shot("activity")
    }

    func testMemory() {
        openHome()
        openFromMenu("Memory")
        // Section headers read out in capitals, so their labels are matched ignoring case.
        let text = { (label: String) in self.app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch }
        XCTAssertTrue(text("About you").waitForExistence(timeout: 5))
        XCTAssertTrue(text("Always in mind").exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "value ENDSWITH ' characters'")).firstMatch.exists, "the always-in-mind gauge says how much is used")
        for gone in ["Remembered", "Archived", "Core"] { XCTAssertFalse(text(gone).exists, gone) }
        shot("memory")
        let everything = text("Everything else")
        for _ in 0..<4 where !everything.isHittable { app.swipeUp() }
        XCTAssertTrue(everything.exists)
        let lessons = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Lessons")).firstMatch
        // The search field floats over the foot of the list, so the whole row must clear it, not just its title.
        let search = app.searchFields.firstMatch
        for _ in 0..<4 where !lessons.isHittable || lessons.frame.maxY > search.frame.minY { app.swipeUp() }
        guard lessons.isHittable else { return }
        // A tap while the list still glides from the swipe only stops it, so the row is tapped once the scroll settles.
        Thread.sleep(forTimeInterval: 1)
        lessons.tap()
        XCTAssertTrue(app.navigationBars["Lessons"].waitForExistence(timeout: 5))
        shot("memory-lessons")
    }

    func testSettings() {
        openHome()
        app.buttons["Rick menu"].tap()
        tapSettingsRow()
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

    private var composerField: XCUIElement { app.descendants(matching: .any)["composerField"] }

    private func send(_ text: String) {
        composerField.tap()
        composerField.typeText(text)
        app.buttons["composerSend"].tap()
    }

    private func clearComposer() {
        let text = composerField.value as? String ?? ""
        guard text != "Message Rick", !text.isEmpty else { return }
        composerField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
    }

    func testComposerSlotFollowsTheText() {
        openHome()
        let mic = app.buttons["composerMic"]
        let send = app.buttons["composerSend"]
        XCTAssertTrue(mic.waitForExistence(timeout: 5))
        XCTAssertFalse(send.exists)
        shot("composer-idle")
        composerField.tap()
        clearComposer()
        XCTAssertTrue(mic.exists)
        composerField.typeText("Hello")
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(mic.exists)
        shot("composer-typing")
        clearComposer()
        XCTAssertTrue(mic.waitForExistence(timeout: 5))
        XCTAssertFalse(send.exists)
    }

    /// The simulator has no speech to hear, so this checks the button, the permission path and that touching the field takes the microphone back.
    /// Permission alerts are answered here, in the open, because an interruption monitor firing on a later tap invalidates the element it was aiming at.
    func testDictationStartsAndStopsOnTouch() {
        openHome()
        let mic = app.buttons["composerMic"]
        XCTAssertTrue(mic.waitForExistence(timeout: 5))
        mic.tap()
        let stop = app.buttons["Stop dictating"]
        let unavailable = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Dictation isn' OR label BEGINSWITH 'Allow Microphone'")).firstMatch
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        let allow = alert.buttons.matching(NSPredicate(format: "label IN {'Allow', 'OK', 'Allow While Using App'}")).firstMatch
        let deadline = Date.now.addingTimeInterval(15)
        while !stop.exists, !unavailable.exists, Date.now < deadline {
            if allow.exists { allow.tap() }
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue(stop.exists || unavailable.exists)
        shot("composer-dictating")
        guard stop.exists else { return }
        XCTAssertTrue(composerField.waitForExistence(timeout: 5))
        composerField.tap()
        XCTAssertTrue(app.buttons["composerMic"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Stop dictating"].exists)
    }

    /// Needs a model that is slow to answer: with none set up the turn fails at once and there is no Stop to see.
    func testComposerShowsStopWhileATurnRuns() throws {
        openHome()
        send("Hello")
        let stop = app.buttons["composerStop"]
        try XCTSkipUnless(stop.waitForExistence(timeout: 3), "needs a model that is slow to answer")
        shot("composer-working")
        XCTAssertFalse(app.buttons["composerMic"].exists)
        if stop.exists { stop.tap() }
        XCTAssertTrue(app.buttons["composerMic"].waitForExistence(timeout: 20))
    }

    func testPastedImageBecomesAnAttachment() throws {
        openHome()
        let size = CGSize(width: 64, height: 64)
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        composerField.tap()
        composerField.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"]
        try XCTSkipUnless(paste.waitForExistence(timeout: 5), "the system offered no Paste for an image")
        paste.tap()
        let allow = app.alerts.buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove'")).firstMatch.waitForExistence(timeout: 10))
        shot("composer-pasted-image")
    }

    func testComposerGrowsWithLongTextAndStops() {
        openHome()
        composerField.tap()
        clearComposer()
        let one = composerField.frame.height
        composerField.typeText(String(repeating: "A long line that wraps. ", count: 12))
        XCTAssertGreaterThan(composerField.frame.height, one)
        XCTAssertLessThan(composerField.frame.maxY, app.frame.maxY)
        shot("composer-long")
        clearComposer()
    }

    func testComposerSurvivesLandscape() {
        openHome()
        composerField.tap()
        clearComposer()
        composerField.typeText("Hello")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(composerField.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["composerSend"].isHittable)
        shot("composer-landscape")
        XCUIDevice.shared.orientation = .portrait
        clearComposer()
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
        let words = "Again \(UUID().uuidString.prefix(6))"
        // The transcript's own row: the send-flight bubble draws the same words above the composer until the row lands.
        let ask = app.collectionViews.staticTexts[words]
        send(words)
        let answered = NSPredicate { _, _ in
            ask.exists && reasons.allElementsBoundByIndex.contains { $0.frame.minY > ask.frame.maxY }
        }
        wait(for: [XCTNSPredicateExpectation(predicate: answered, object: nil)], timeout: 20)
        XCTAssertEqual(app.buttons.matching(identifier: "Open Settings").count, 1)
    }

    private func waitUntil(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 10) {
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: timeout)
    }

    /// The pending approval is the last row of the seeded thread, so its Review button is the lowest thing the transcript draws, and the card pads 16 pt below it.
    func testKeyboardUpLeavesTheLastMessageAboveTheComposer() {
        openHome()
        let review = app.buttons["Review"]
        func assertClearOfComposer(_ when: String) {
            for _ in 0..<3 { app.swipeUp(velocity: .fast) }
            XCTAssertTrue(review.exists, when)
            XCTAssertLessThanOrEqual(review.frame.maxY + 16, composerField.frame.minY, when)
        }
        composerField.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        assertClearOfComposer("keyboard up")
        shot("keyboard-bottom")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        waitUntil(app.keyboards.firstMatch, "exists == false")
        assertClearOfComposer("keyboard down")
    }

    func testSendingFromHighUpScrollsToTheBottom() {
        openHome()
        let top = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Today' OR label BEGINSWITH 'Yesterday'")).firstMatch
        composerField.tap()
        composerField.typeText("Scroll check")
        for _ in 0..<6 where !top.isHittable { app.swipeDown(velocity: .fast) }
        XCTAssertTrue(top.isHittable)
        app.buttons["composerSend"].tap()
        let review = app.buttons["Review"]
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        waitUntil(review, "isHittable == true")
        shot("sent-from-top")
        XCTAssertTrue(review.isHittable)
        XCTAssertLessThanOrEqual(review.frame.maxY, composerField.frame.minY)
    }

    func testAttachMenu() {
        openHome()
        app.buttons["composerAttach"].tap()
        XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Files"].exists)
        shot("attach-menu")
    }

    func testModelPickerAndKeyEntry() {
        openHome()
        app.buttons["Rick menu"].tap()
        tapSettingsRow()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Model'")).firstMatch.tap()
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
        app.buttons["Rick menu"].tap()
        tapSettingsRow()
        app.buttons["Dark"].tap()
        app.buttons["Green"].tap()
        shot("settings-dark-green")
        app.buttons["System"].tap()
        app.buttons["Blue"].tap()
    }

    private func menuRow(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// The menu is a lazy list, so at the largest text sizes its Settings row is not drawn until the list scrolls to it.
    private func tapSettingsRow() {
        let row = menuRow("Settings")
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        row.tap()
    }

    private func openFromMenu(_ title: String) {
        app.buttons["Rick menu"].tap()
        menuRow(title).tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
    }
}
