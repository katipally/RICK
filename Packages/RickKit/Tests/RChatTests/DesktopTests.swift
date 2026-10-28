import AppKit
import FoundationModels
import Testing
@testable import RChat

@MainActor
private final class FakeDesktop: DesktopDriving {
    var listed: [DesktopWindow] = [DesktopWindow(id: 17, bundleID: "com.rick.fixture", pid: 4711,
        title: "Fixture", frame: CGRect(x: -1200, y: 100, width: 800, height: 600))]
    var performed: [DesktopOperation] = []
    var observations = 0
    var failCapture = false
    var failInput = false
    var finished = false
    var launched: [String] = []
    func windows(bundleID: String) async throws -> [DesktopWindow] {
        listed.filter { bundleID.isEmpty || $0.bundleID == bundleID }
    }
    func launch(bundleID: String) async throws { launched.append(bundleID) }
    func observe(_ window: DesktopWindow, fullDisplay: Bool = false) async throws -> DesktopObservation {
        observations += 1
        if failCapture { throw ChatError.invalidRequest("Capture failed") }
        let context = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        return DesktopObservation(window: window, image: context.makeImage()!)
    }
    func perform(_ args: DesktopArguments, observation: DesktopObservation) async throws {
        performed.append(args.operation)
        if failInput { throw ChatError.invalidRequest("Input may have partially completed") }
    }
    func finish() { finished = true }
}

@MainActor private final class EnableState { var enabled = true }

@MainActor
private func observedSession(driver: FakeDesktop,
                             approve: @escaping ComputerUseSession.Approval = { _ in true },
                             now: @escaping @MainActor () -> Date = { .now }) async throws -> DesktopSession {
    let session = DesktopSession(driver: driver, isEnabled: { true }, approve: approve, now: now)
    _ = try await session.execute(.init(operation: .windows))
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    return session
}

@Test func screenshotCoordinatesHandleScalingAndNegativeDisplayOrigins() throws {
    let mapping = DesktopCoordinates(frame: CGRect(x: -1600, y: -300, width: 1600, height: 1200), width: 800, height: 600)
    #expect(try mapping.point(x: 400, y: 300) == CGPoint(x: -800, y: 300))
    #expect(try mapping.point(x: 0, y: 0) == CGPoint(x: -1600, y: -300))
    #expect(throws: ChatError.self) { try mapping.point(x: 800, y: 0) }
    #expect(throws: ChatError.self) { try mapping.point(x: -1, y: 0) }
    #expect(throws: ChatError.self) { try mapping.point(x: 1, y: 600) }
}

@Test func keyboardChordsAreParsedAndUnknownKeysRejected() throws {
    let chord = try DesktopKey.parse("cmd+shift+l")
    #expect(chord.code == 37)
    #expect(chord.flags.contains(.maskCommand))
    #expect(chord.flags.contains(.maskShift))
    #expect(try DesktopKey.parse("RETURN").code == 36)
    #expect(throws: ChatError.self) { try DesktopKey.parse("CMD+made-up-key") }
    #expect(throws: ChatError.self) { try DesktopKey.parse("SHELL+L") }
}

@Test @MainActor func desktopRequiresKnownWindowAndFreshSnapshot() async throws {
    let driver = FakeDesktop()
    let session = try await observedSession(driver: driver)
    do {
        _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: "invented", x: 20, y: 20))
        Issue.record("Invented screenshot IDs must fail")
    } catch { #expect(error.localizedDescription.contains("stale")) }
    #expect(driver.performed.isEmpty)
    let oldID = session.snapshotID
    _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
        snapshotID: oldID, x: 20, y: 20))
    #expect(driver.performed == [.click])
    #expect(driver.observations == 2)
    #expect(session.snapshotID != oldID)
    do {
        _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: oldID, x: 20, y: 20))
        Issue.record("Consumed screenshots must fail")
    } catch { #expect(driver.performed.count == 1) }
}

@Test @MainActor func desktopApprovesAppOnlyOncePerTurnAndDenialStopsTurn() async throws {
    let driver = FakeDesktop()
    var approvals = 0
    let session = try await observedSession(driver: driver, approve: { _ in approvals += 1; return true })
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    #expect(approvals == 1)
    let denied = DesktopSession(driver: driver, isEnabled: { true }, approve: { _ in false })
    _ = try await denied.execute(.init(operation: .windows))
    do {
        _ = try await denied.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
        Issue.record("Expected denial")
    } catch { #expect(!denied.canContinue) }
    let count = driver.observations
    do {
        _ = try await denied.execute(.init(operation: .launch, bundleID: "com.rick.fixture"))
        Issue.record("No operations after denial")
    } catch { #expect(driver.launched.isEmpty) }
    #expect(driver.observations == count)
}

@Test @MainActor func desktopExpiresSnapshotsAndRejectsInvalidCoordinates() async throws {
    let driver = FakeDesktop()
    var date = Date()
    let session = try await observedSession(driver: driver, now: { date })
    date = date.addingTimeInterval(31)
    do {
        _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: session.snapshotID, x: 10, y: 10))
        Issue.record("Expired screenshot cannot drive input")
    } catch { #expect(driver.performed.isEmpty) }
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    do {
        _ = try await session.execute(.init(operation: .drag, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: session.snapshotID, x: 10, y: 10, endX: 900, endY: 10))
        Issue.record("Out-of-image destination cannot drive input")
    } catch { #expect(driver.performed.isEmpty) }
}

@Test @MainActor func failedScreenshotAfterInputDoesNotReplayInput() async throws {
    let driver = FakeDesktop()
    let session = try await observedSession(driver: driver)
    let id = session.snapshotID
    driver.failCapture = true
    do {
        _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: id, x: 10, y: 10))
        Issue.record("Expected screenshot failure")
    } catch { #expect(error.localizedDescription.contains("Capture failed")) }
    #expect(driver.performed == [.click])
    #expect(session.snapshotID.isEmpty)
    driver.failCapture = false
    do {
        _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: id, x: 10, y: 10))
        Issue.record("Old screenshot must remain invalid after capture failure")
    } catch { #expect(driver.performed == [.click]) }
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    #expect(!session.snapshotID.isEmpty)
    #expect(driver.performed == [.click])
}

@Test @MainActor func localPlannerBindsOnlyToItsObservedSnapshotAndRequiresObservationFirst() async throws {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, isEnabled: { true }, approve: { _ in true })
    _ = try await session.execute(.init(operation: .windows))
    let first = try session.bindDecision(.init(operation: .typeText, bundleID: "com.rick.fixture", text: "hello"), to: nil)
    #expect(first.operation == .observe)
    #expect(first.windowID == 17)
    #expect(driver.performed.isEmpty)
    _ = try await session.execute(first)
    let binding = try #require(session.binding)
    let action = try session.bindDecision(.init(operation: .click, bundleID: "com.rick.fixture", snapshotID: "invented", x: 20, y: 20), to: binding)
    #expect(action.snapshotID == binding.snapshotID)
    #expect(action.windowID == 17)
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    do {
        _ = try await session.execute(action)
        Issue.record("A decision must not borrow a newer screenshot token")
    } catch { #expect(driver.performed.isEmpty) }
}

@Test @MainActor func repeatedClickIsBlockedEvenWithFreshScreenshot() async throws {
    let driver = FakeDesktop()
    let session = try await observedSession(driver: driver)
    _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
        snapshotID: session.snapshotID, x: 40, y: 40))
    do {
        _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: session.snapshotID, x: 42, y: 41))
        Issue.record("Repeated side effect should be blocked")
    } catch { #expect(error.localizedDescription.contains("duplicate")) }
    #expect(driver.performed == [.click])
}

@Test @MainActor func partialInputFailureRequiresReobservation() async throws {
    let driver = FakeDesktop()
    let session = try await observedSession(driver: driver)
    driver.failInput = true
    do {
        _ = try await session.execute(.init(operation: .typeText, bundleID: "com.rick.fixture", windowID: 17,
            snapshotID: session.snapshotID, text: "hello"))
        Issue.record("Expected partial input failure")
    } catch { #expect(session.snapshotID.isEmpty) }
    #expect(driver.observations == 1)
    #expect(driver.performed == [.typeText])
}

@Test @MainActor func desktopRevocationAndFinishPreventFurtherInput() async throws {
    let driver = FakeDesktop()
    let state = EnableState()
    let session = DesktopSession(driver: driver, isEnabled: { state.enabled }, approve: { _ in true })
    _ = try await session.execute(.init(operation: .windows))
    state.enabled = false
    do {
        _ = try await session.execute(.init(operation: .launch, bundleID: "com.rick.fixture"))
        Issue.record("Disabled session must fail")
    } catch { #expect(driver.launched.isEmpty) }
    state.enabled = true
    session.finish()
    #expect(driver.finished)
    do {
        _ = try await session.execute(.init(operation: .windows))
        Issue.record("Finished session must fail")
    } catch { #expect(error.localizedDescription.contains("stopped")) }
}

private struct RepeatingDecider: DesktopDeciding {
    func decide(request: ModelRequest, observation: Prompt, history: [String], screenMetadata: String?) async throws -> DesktopDecision {
        .action(.init(operation: .windows))
    }
}

private struct FixtureDecider: DesktopDeciding {
    func decide(request: ModelRequest, observation: Prompt, history: [String], screenMetadata: String?) async throws -> DesktopDecision {
        let decision = try await AppleDesktopDecider().decide(request: request, observation: observation, history: history, screenMetadata: screenMetadata)
        print("Fixture decision: \(decision)")
        return decision
    }
}

@Test @MainActor func desktopAgentStopsAtItsStepBudget() async throws {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, isEnabled: { true }, approve: { _ in true })
    var failed = false
    do {
        for try await _ in LocalDesktopAgent(session: session, decider: RepeatingDecider())
            .stream(ModelRequest(messages: [.user("Fixture task")])) { }
    } catch { failed = error.localizedDescription.contains("40-step") }
    #expect(failed)
    #expect(driver.performed.isEmpty)
}

/// Runs only against scripts/desktop-fixture.swift, never a user's document.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_DESKTOP_TESTS"] == "1"))
@MainActor func realMacDesktopInputAndCapture() async throws {
    _ = NSApplication.shared
    for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.rick.desktop-fixture") { app.terminate() }
    for _ in 0..<20 {
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.rick.desktop-fixture").isEmpty { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    let fixture = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/tmp/RickDesktopFixture.app"), configuration: .init())
    defer { fixture.terminate() }
    try await Task.sleep(for: .milliseconds(400))
    let driver = MacDesktopDriver(stop: { })
    defer { driver.finish() }
    guard let window = try await driver.windows(bundleID: "com.rick.desktop-fixture").first else {
        throw ChatError.invalidRequest("Open /tmp/RickDesktopFixture.app before this opt-in test.")
    }
    var observation = try await driver.observe(window)
    func action(_ operation: DesktopOperation, point: CGPoint? = nil, text: String = "") -> DesktopArguments {
        guard let point else { return DesktopArguments(operation: operation, bundleID: window.bundleID, windowID: window.id, text: text) }
        return DesktopArguments(operation: operation, bundleID: window.bundleID, windowID: window.id,
            x: Int((point.x - observation.captureFrame.minX) * CGFloat(observation.image.width) / observation.captureFrame.width),
            y: Int((point.y - observation.captureFrame.minY) * CGFloat(observation.image.height) / observation.captureFrame.height), text: text)
    }
    let field = CGPoint(x: window.frame.minX + 200, y: window.frame.maxY - 336)
    try await driver.perform(action(.click, point: field), observation: observation)
    observation = try await driver.observe(window)
    try await driver.perform(action(.typeText, text: "Rick 🧪 Unicode"), observation: observation)
    observation = try await driver.observe(window)
    let unicodeState = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "/tmp/rick-desktop-fixture-state.json"))) as? [String: Any]
    #expect(unicodeState?["text"] as? String == "Rick 🧪 Unicode")
    try await driver.perform(action(.key, text: "CMD+A"), observation: observation)
    observation = try await driver.observe(window)
    try await driver.perform(action(.typeText, text: "Rick desktop verified"), observation: observation)
    observation = try await driver.observe(window)
    let button = CGPoint(x: window.frame.minX + 160, y: window.frame.maxY - 278)
    try await driver.perform(action(.click, point: button), observation: observation)
    observation = try await driver.observe(window)
    let blank = CGPoint(x: window.frame.minX + 520, y: window.frame.maxY - 120)
    try await driver.perform(action(.rightClick, point: blank), observation: observation)
    observation = try await driver.observe(window)
    try await driver.perform(action(.doubleClick, point: blank), observation: observation)
    observation = try await driver.observe(window)
    var drag = action(.drag, point: blank)
    drag.endX = drag.x + 20; drag.endY = drag.y + 20
    try await driver.perform(drag, observation: observation)
    observation = try await driver.observe(window)
    var scroll = action(.scroll, point: blank)
    scroll.amount = 200
    try await driver.perform(scroll, observation: observation)
    observation = try await driver.observe(window)
    let data = try Data(contentsOf: URL(fileURLWithPath: "/tmp/rick-desktop-fixture-state.json"))
    let state = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(state["text"] as? String == "Rick desktop verified")
    #expect((state["clicks"] as? Int ?? 0) > 0)
    #expect((state["rightClicks"] as? Int ?? 0) > 0)
    #expect((state["doubleClicks"] as? Int ?? 0) > 0)
    #expect((state["dragEvents"] as? Int ?? 0) > 0)
    #expect((state["scrollEvents"] as? Int ?? 0) > 0)
    let png = try #require(NSBitmapImageRep(cgImage: observation.image).representation(using: .png, properties: [:]))
    try png.write(to: URL(fileURLWithPath: "/tmp/rick-desktop-live.png"))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_AGENT_DESKTOP_TESTS"] == "1"))
@MainActor func realAppleAgentCompletesNativeFixtureTask() async throws {
    _ = NSApplication.shared
    for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.rick.desktop-fixture") { app.terminate() }
    try await Task.sleep(for: .milliseconds(300))
    let fixture = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/tmp/RickDesktopFixture.app"), configuration: .init())
    defer { fixture.terminate() }
    try await Task.sleep(for: .milliseconds(400))
    let session = DesktopSession(driver: MacDesktopDriver(stop: {}), isEnabled: { true }, approve: { summary in
        // No app except this disposable fixture can be approved by this test.
        summary.hasPrefix("Allow Rick to see and control com.rick.desktop-fixture for")
    }, report: { print("Fixture agent: \($0)") })
    defer { session.finish() }
    var answer = ""
    for try await event in LocalDesktopAgent(session: session, decider: FixtureDecider()).stream(ModelRequest(
        messages: [.user("Use the already open Rick Desktop Fixture app (bundle ID com.rick.desktop-fixture). Type Local agent verified into its input field, then click Apply fixture. Verify the result. Do not use any other app.")], maxTokens: 1024)) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    let data = try Data(contentsOf: URL(fileURLWithPath: "/tmp/rick-desktop-fixture-state.json"))
    let state = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(state["text"] as? String == "Local agent verified", "Agent reply: \(answer)")
    #expect(state["clicks"] as? Int == 1, "Agent must apply once. Reply: \(answer)")
    #expect(!answer.isEmpty)
}

@MainActor func checkAppleDesktopDecisionSeesScreenshot() async throws {
    let driver = FakeDesktop()
    let session = try await observedSession(driver: driver)
    let prompt = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    let perception = try await LanguageModelSession(instructions: "Describe the attached image. What is its solid background color? Answer directly.")
        .respond(to: prompt, options: GenerationOptions(maximumResponseTokens: 128))
    #expect(perception.content.localizedCaseInsensitiveContains("blue"), "Perception returned: \(perception.content)")
    let decision = try await AppleDesktopDecider().decide(
        request: ModelRequest(messages: [.user("Look at the screenshot provided in the latest observation and tell me its solid background color. Answer directly without using any apps or clicking.")]),
        observation: prompt, history: [], screenMetadata: session.screenMetadata)
    #expect(decision.complete)
    #expect(decision.message.localizedCaseInsensitiveContains("blue"))
    #expect(driver.performed.isEmpty)
}
