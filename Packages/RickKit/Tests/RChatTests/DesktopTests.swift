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
    var elements: [DesktopElement] = []
    func windows(bundleID: String) async throws -> [DesktopWindow] {
        listed.filter { bundleID.isEmpty || $0.bundleID == bundleID }
    }
    func launch(bundleID: String) async throws { launched.append(bundleID) }
    func observe(_ window: DesktopWindow, fullDisplay: Bool = false, maxPixels: Int = .max) async throws -> DesktopObservation {
        observations += 1
        if failCapture { throw ChatError.invalidRequest("Capture failed") }
        let context = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        return DesktopObservation(window: window, image: context.makeImage()!, elements: elements)
    }
    func perform(_ args: DesktopArguments, observation: DesktopObservation) async throws {
        performed.append(args.operation)
        if failInput { throw ChatError.invalidRequest("Input may have partially completed") }
    }
    func finish() { finished = true }
}

/// Vision's first run can take longer than the 30 s a screenshot may be acted on, so tests never read the real clock.
private let frozenNow = Date(timeIntervalSince1970: 1_800_000_000)

@MainActor
private func consent(_ approve: @escaping ComputerUseSession.Approval = { _ in true }) -> AppConsent {
    AppConsent(approveApp: approve, approveAction: approve)
}

@MainActor
private func observedSession(driver: FakeDesktop,
                             approve: @escaping ComputerUseSession.Approval = { _ in true },
                             now: @escaping @MainActor () -> Date = { frozenNow }) async throws -> DesktopSession {
    let session = DesktopSession(driver: driver, consent: consent(approve), maxPixels: .max, now: now)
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
    let denied = DesktopSession(driver: driver, consent: consent { _ in false }, maxPixels: .max, now: { frozenNow })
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
    let session = DesktopSession(driver: driver, consent: consent(), maxPixels: .max, now: { frozenNow })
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

@Test @MainActor func desktopFinishPreventsFurtherInput() async throws {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, consent: consent(), maxPixels: .max, now: { frozenNow })
    _ = try await session.execute(.init(operation: .windows))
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
    func verify(request: ModelRequest, claim: String, observation: Prompt, screenMetadata: String?) async throws -> CompletionVerdict {
        CompletionVerdict(satisfied: true, evidence: "")
    }
}

private struct FixtureDecider: DesktopDeciding {
    let inner = ModelDesktopDecider(backend: .apple)
    func decide(request: ModelRequest, observation: Prompt, history: [String], screenMetadata: String?) async throws -> DesktopDecision {
        let decision = try await inner.decide(request: request, observation: observation, history: history, screenMetadata: screenMetadata)
        print("Fixture decision: \(decision)")
        return decision
    }
    func verify(request: ModelRequest, claim: String, observation: Prompt, screenMetadata: String?) async throws -> CompletionVerdict {
        try await inner.verify(request: request, claim: claim, observation: observation, screenMetadata: screenMetadata)
    }
}

@Test @MainActor func desktopAgentStopsAtItsStepBudget() async throws {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, consent: consent(), budget: ComputerBudget(calls: 100), maxPixels: .max, now: { frozenNow })
    var failed = false
    do {
        for try await _ in LocalDesktopAgent(session: session, decider: RepeatingDecider())
            .stream(ModelRequest(messages: [.user("Fixture task")])) { }
    } catch { failed = error.localizedDescription.contains("40-step") }
    #expect(failed)
    #expect(driver.performed.isEmpty)
}

@MainActor private final class Asked {
    var actions: [String] = []
    func consent() -> AppConsent {
        AppConsent(approveApp: { _ in true }, approveAction: { [self] text in actions.append(text); return true })
    }
}

private let terminal = DesktopWindow(id: 29, bundleID: "com.apple.Terminal", pid: 4712, title: "bash", frame: CGRect(x: 0, y: 0, width: 800, height: 600))

@Test @MainActor func aClickOnAnAccessibilityDeleteButtonAsksEvenWithRawCoordinates() async throws {
    let driver = FakeDesktop()
    driver.elements = [element("AXButton", "Delete", CGRect(x: -1100, y: 200, width: 80, height: 30))]
    let asked = Asked()
    let session = DesktopSession(driver: driver, consent: asked.consent(), maxPixels: .max, now: { frozenNow })
    _ = try await session.execute(.init(operation: .windows))
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17, snapshotID: session.snapshotID, x: 140, y: 115))
    #expect(asked.actions.count == 1 && asked.actions[0].contains("Delete"))
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.rick.fixture", windowID: 17))
    _ = try await session.execute(.init(operation: .click, bundleID: "com.rick.fixture", windowID: 17, snapshotID: session.snapshotID, x: 700, y: 500))
    #expect(asked.actions.count == 1, "a click elsewhere does not ask")
}

@Test func aPointLandsOnTheCaptionOfAnUnlabelledButton() {
    let button = Mark(id: 1, rect: CGRect(x: 100, y: 100, width: 200, height: 40), label: "", kind: "button", ref: nil)
    let caption = DesktopText(text: "Delete account", x: 130, y: 120, rect: CGRect(x: 110, y: 110, width: 60, height: 20))
    let far = DesktopText(text: "Delete everything", x: 600, y: 500, rect: CGRect(x: 580, y: 490, width: 80, height: 20))
    let texts = DesktopSession.landing(at: CGPoint(x: 250, y: 120), marks: [button], text: [caption, far], imageArea: 480_000)
    #expect(ComputerSafety.isDestructive(texts))
    #expect(!texts.contains("Delete everything"))
    #expect(!ComputerSafety.isDestructive(DesktopSession.landing(at: CGPoint(x: 700, y: 20), marks: [button], text: [caption, far], imageArea: 480_000)))
}

@Test @MainActor func visualTypingAndKeysIntoATerminalAskWithTheExactText() async throws {
    let driver = FakeDesktop()
    driver.listed.append(terminal)
    let asked = Asked()
    let session = DesktopSession(driver: driver, consent: asked.consent(), maxPixels: .max, now: { frozenNow })
    _ = try await session.execute(.init(operation: .windows))
    _ = try await session.execute(.init(operation: .observe, bundleID: "com.apple.Terminal", windowID: 29))
    _ = try await session.execute(.init(operation: .typeText, bundleID: "com.apple.Terminal", windowID: 29, snapshotID: session.snapshotID, text: "rm -rf ~/Documents\n"))
    #expect(asked.actions.count == 1 && asked.actions[0].contains("rm -rf ~/Documents"))
    _ = try await session.execute(.init(operation: .key, bundleID: "com.apple.Terminal", windowID: 29, snapshotID: session.snapshotID, text: "RETURN"))
    #expect(asked.actions.count == 2)
    #expect(driver.performed == [.typeText, .key])
}

@Test @MainActor func oneBudgetCoversBothTools() async throws {
    let budget = ComputerBudget(calls: 2)
    let fixture = FakeDesktop()
    let session = DesktopSession(driver: fixture, consent: consent(), budget: budget, maxPixels: .max, now: { frozenNow })
    _ = try await session.execute(.init(operation: .windows))
    try budget.spend()
    do { _ = try await session.execute(.init(operation: .windows)); Issue.record("The shared budget is spent") }
    catch { #expect(error.localizedDescription.contains("limit")); #expect(!session.canContinue) }
    let expired = ComputerBudget(calls: 10, time: .zero)
    #expect(expired.exhausted)
}

@Test @MainActor func theLastAdmittedComputerCallCanFinish() async throws {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, consent: consent(), budget: ComputerBudget(calls: 1), maxPixels: .max, now: { frozenNow })
    _ = try await session.execute(.init(operation: .windows))
    #expect(!session.canContinue)
    do { _ = try await session.execute(.init(operation: .windows)); Issue.record("Expected spent call budget") }
    catch { #expect(error.localizedDescription.contains("limit")) }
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
    let session = DesktopSession(driver: MacDesktopDriver(stop: {}), consent: consent { summary in
        // No app except this disposable fixture can be approved by this test.
        summary.hasPrefix("Allow Rick to control com.rick.desktop-fixture for this task?")
    }, trace: ToolTrace(), maxPixels: ImageBudget.maxPixels(contextSize: 16_384))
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
    let decision = try await ModelDesktopDecider(backend: .apple).decide(
        request: ModelRequest(messages: [.user("Look at the screenshot provided in the latest observation and tell me its solid background color. Answer directly without using any apps or clicking.")]),
        observation: prompt, history: [], screenMetadata: session.screenMetadata)
    #expect(decision.complete)
    #expect(decision.message.localizedCaseInsensitiveContains("blue"))
    #expect(driver.performed.isEmpty)
}

// MARK: - Set of Marks

private func element(_ role: String, _ label: String, _ frame: CGRect, ref: String = "0.0~aaaa") -> DesktopElement {
    DesktopElement(ref: ref, role: role, label: label, frame: frame)
}

private func ocr(_ text: String, _ rect: CGRect) -> DesktopText {
    DesktopText(text: text, x: Int(rect.midX), y: Int(rect.midY), rect: rect)
}

@Test func marksComeFromElementsFirstThenUncoveredTextInReadingOrder() {
    // A window at a negative origin, shown at half size.
    let frame = CGRect(x: -1000, y: 200, width: 800, height: 600)
    let size = CGSize(width: 400, height: 300)
    let marks = SetOfMarks.build(
        elements: [element("AXButton", "Save", CGRect(x: -900, y: 500, width: 100, height: 40)),
                   element("AXTextField", "Name", CGRect(x: -900, y: 300, width: 200, height: 40)),
                   element("AXGroup", "Everything", frame)],
        texts: [ocr("Save", CGRect(x: 50, y: 150, width: 50, height: 20)),
                ocr("Footer note", CGRect(x: 20, y: 270, width: 120, height: 14))],
        captureFrame: frame, imageSize: size, maxMarks: 20)
    #expect(marks.map(\.label) == ["Name", "Save", "Footer note"], "full-window group is dropped, covered OCR 'Save' is not duplicated")
    #expect(marks.map(\.id) == [1, 2, 3])
    #expect(marks[0].kind == "textfield" && marks[0].ref == "0.0~aaaa")
    #expect(marks[2].kind == "text" && marks[2].ref == nil)
    #expect(marks[1].rect == CGRect(x: 50, y: 150, width: 50, height: 20))
}

@Test func markNumbersMapToImagePixelsAndScreenPointsOnAnyDisplay() throws {
    let frame = CGRect(x: -1600, y: -300, width: 1600, height: 1200)
    let size = CGSize(width: 800, height: 600)
    let marks = SetOfMarks.build(elements: [element("AXButton", "OK", CGRect(x: -800, y: 300, width: 200, height: 100))],
                                 texts: [], captureFrame: frame, imageSize: size, maxMarks: 10)
    let mark = try #require(marks.first)
    #expect(mark.center == CGPoint(x: 450, y: 325))
    let args = try DesktopSession.resolveMarks(.init(operation: .drag, bundleID: "b", mark: 1, endMark: 1), marks: marks)
    #expect(args.x == 450 && args.y == 325 && args.endX == 450 && args.endY == 325)
    let coordinates = DesktopCoordinates(frame: frame, width: 800, height: 600)
    #expect(try coordinates.point(x: args.x, y: args.y) == CGPoint(x: -700, y: 350))
    #expect(throws: ChatError.self) { try DesktopSession.resolveMarks(.init(operation: .click, bundleID: "b", mark: 9), marks: marks) }
    #expect(try DesktopSession.resolveMarks(.init(operation: .click, bundleID: "b", x: 5, y: 6), marks: marks).x == 5)
}

@Test func marksAreCappedAndRenderingKeepsTheImageSize() throws {
    let frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let many = (0..<200).map { element("AXButton", "B\($0)", CGRect(x: CGFloat($0 % 20) * 50, y: CGFloat($0 / 20) * 50, width: 40, height: 40)) }
    let marks = SetOfMarks.build(elements: many, texts: [], captureFrame: frame, imageSize: frame.size, maxMarks: 30)
    #expect(marks.count == 30)
    let context = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let blank = try #require(context.makeImage())
    let drawn = SetOfMarks.render(blank, marks: [Mark(id: 1, rect: CGRect(x: 20, y: 20, width: 100, height: 40), label: "x", kind: "button", ref: nil)])
    #expect(drawn.width == 300 && drawn.height == 200)
    #expect(drawn.dataProvider?.data != blank.dataProvider?.data)
    #expect(SetOfMarks.render(blank, marks: []).width == 300)
}

@Test func screenshotsScaleToTheModelBudgetWithoutUpscaling() throws {
    #expect(ImageBudget.maxPixels(contextSize: 16_384) > ImageBudget.maxPixels(contextSize: 4_096))
    #expect(ImageBudget.maxPixels(contextSize: 0) > 0)
    let fitted = ImageBudget.fit(width: 5_760, height: 3_240, maxPixels: 800_000)
    #expect(fitted.width * fitted.height <= 800_000)
    #expect(abs(Double(fitted.width) / Double(fitted.height) - 16.0 / 9.0) < 0.01)
    #expect(ImageBudget.fit(width: 400, height: 300, maxPixels: 800_000) == (400, 300))
    let context = try #require(CGContext(data: nil, width: 2_000, height: 1_000, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let small = ImageBudget.downscale(image, maxPixels: 200_000)
    #expect(small.width * small.height <= 200_000 && small.width == small.height * 2)
    #expect(ImageBudget.downscale(image, maxPixels: .max).width == 2_000)
}

// MARK: - Vision path selection

@Test func visualPathUsesOneCallOnlyForVisionModelsThatAreNotTheAppleSystemModel() {
    #expect(VisualPath.select(declaresVision: true, isAppleSystem: false, appleCanObserve: true) == .single)
    #expect(VisualPath.select(declaresVision: true, isAppleSystem: false, appleCanObserve: false) == .single)
    #expect(VisualPath.select(declaresVision: false, isAppleSystem: false, appleCanObserve: true) == .observerThenPlanner)
    #expect(VisualPath.select(declaresVision: true, isAppleSystem: true, appleCanObserve: true) == .observerThenPlanner)
    #expect(VisualPath.select(declaresVision: false, isAppleSystem: false, appleCanObserve: false) == nil)
    #expect(VisualPath.select(declaresVision: true, isAppleSystem: true, appleCanObserve: false) == nil)
}

// MARK: - Visual verification and the completion check

@Test func visualVerifierComparesScreensBeforeAndAfter() {
    let before = VisualSnapshot(texts: ["Compose", "Inbox"], windows: [1])
    let changed = VisualSnapshot(texts: ["Compose", "Inbox", "To:"], windows: [1, 2])
    let same = before
    let click = DesktopArguments(operation: .click, bundleID: "b")
    #expect(VisualVerifier.check(click, before: before, after: changed)?.ok == true)
    #expect(VisualVerifier.check(click, before: before, after: changed)?.text.contains("a window appeared") == true)
    #expect(VisualVerifier.check(click, before: before, after: same)?.ok == false)
    let typing = DesktopArguments(operation: .typeText, bundleID: "b", text: "Hello there")
    #expect(VisualVerifier.check(typing, before: before, after: VisualSnapshot(texts: ["Hellothere body"], windows: [1]))?.ok == true)
    #expect(VisualVerifier.check(typing, before: before, after: same)?.ok == false)
    #expect(VisualVerifier.check(.init(operation: .wait, bundleID: "b"), before: before, after: same) == nil)
}

private final class ScriptedDecider: DesktopDeciding, @unchecked Sendable {
    private let lock = NSLock()
    private var decisions: [DesktopDecision]
    private var verdicts: [CompletionVerdict]
    private(set) var histories: [[String]] = []
    private(set) var verifyCalls = 0
    init(_ decisions: [DesktopDecision], verdicts: [CompletionVerdict] = []) { self.decisions = decisions; self.verdicts = verdicts }
    func decide(request: ModelRequest, observation: Prompt, history: [String], screenMetadata: String?) async throws -> DesktopDecision {
        lock.withLock { histories.append(history); return decisions.isEmpty ? .reply("out of script") : decisions.removeFirst() }
    }
    func verify(request: ModelRequest, claim: String, observation: Prompt, screenMetadata: String?) async throws -> CompletionVerdict {
        lock.withLock { verifyCalls += 1; return verdicts.isEmpty ? CompletionVerdict(satisfied: true, evidence: "") : verdicts.removeFirst() }
    }
}

@MainActor
private func agentAnswer(_ decider: ScriptedDecider) async throws -> (String, FakeDesktop) {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, consent: consent(), maxPixels: .max, now: { frozenNow })
    var answer = ""
    for try await event in LocalDesktopAgent(session: session, decider: decider).stream(ModelRequest(messages: [.user("Click it")])) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    return (answer, driver)
}

private let observeFixture = DesktopDecision.action(.init(operation: .observe, bundleID: "com.rick.fixture"))
private let clickFixture = DesktopDecision.action(.init(operation: .click, bundleID: "com.rick.fixture", x: 20, y: 20))

@Test @MainActor func failedVerificationFeedsIntoTheNextDecision() async throws {
    let decider = ScriptedDecider([observeFixture, clickFixture, .reply("Clicked")])
    let (answer, driver) = try await agentAnswer(decider)
    #expect(driver.performed == [.click])
    #expect(answer == "Clicked")
    // The fake screen never changes, so the click cannot be verified, and the planner is told.
    #expect(decider.histories[2].contains { $0.contains("NOT verified") })
}

@Test @MainActor func aClaimIsCheckedBeforeSuccessIsReported() async throws {
    let rejecting = ScriptedDecider([observeFixture, clickFixture, .reply("Done"), .reply("Really done"), .reply("Surely done")],
                                    verdicts: Array(repeating: CompletionVerdict(satisfied: false, evidence: "The dialog is still open."), count: 3))
    let (answer, driver) = try await agentAnswer(rejecting)
    #expect(answer.hasPrefix("I could not confirm this finished."))
    #expect(answer.contains("The dialog is still open."))
    #expect(rejecting.verifyCalls == 3)
    #expect(driver.observations == 5, "initial observation, post-input capture, and a new capture for each completion check")
    #expect(rejecting.histories.last?.contains { $0.contains("Completion check rejected") } == true)

    let recovering = ScriptedDecider([observeFixture, clickFixture, .reply("Done"), .reply("Done for real")],
                                     verdicts: [CompletionVerdict(satisfied: false, evidence: "Not yet."), CompletionVerdict(satisfied: true, evidence: "Visible.")])
    #expect(try await agentAnswer(recovering).0 == "Done for real")

    let reading = ScriptedDecider([observeFixture, .reply("The window is blue")])
    #expect(try await agentAnswer(reading).0 == "The window is blue")
    #expect(reading.verifyCalls == 0, "answering from the screen needs no proof")
}

@Test @MainActor func visualReceiptRequiresIndependentReviewAndIsInvalidatedByNewOperations() async throws {
    let driver = FakeDesktop()
    let session = DesktopSession(driver: driver, consent: consent(), maxPixels: .max, now: { frozenNow })
    let decider = ScriptedDecider([observeFixture, clickFixture, .reply("Done")],
        verdicts: [CompletionVerdict(satisfied: true, evidence: "The requested blue control is visible.")])
    for try await _ in LocalDesktopAgent(session: session, decider: decider).stream(ModelRequest(messages: [.user("Click the blue control")])) {}
    let receipt = try #require(session.completionReceipt)
    #expect(receipt.source == "visual" && receipt.expected == "Click the blue control")
    #expect(receipt.bundleID == "com.rick.fixture" && receipt.actual.contains("blue control"))
    #expect(driver.observations == 3)
    _ = try await session.execute(.init(operation: .windows))
    #expect(session.completionReceipt == nil)
}

@Test @MainActor func visualReceiptRefusesOldSnapshotsExpiredScreensClosedWindowsAndStop() async throws {
    let driver = FakeDesktop()
    var date = Date.now
    let session = try await observedSession(driver: driver, now: { date })
    let id = session.snapshotID
    let verdict = CompletionVerdict(satisfied: true, evidence: "Visible")
    try await session.recordCompletion(verdict, goal: "Read the window", snapshot: "invented")
    #expect(session.completionReceipt == nil)
    date = date.addingTimeInterval(31)
    try await session.recordCompletion(verdict, goal: "Read the window", snapshot: id)
    #expect(session.completionReceipt == nil)
    _ = try await session.completionObservation()
    driver.listed = []
    try await session.recordCompletion(verdict, goal: "Read the window", snapshot: session.snapshotID)
    #expect(session.completionReceipt == nil)
    session.finish()
    do { try await session.recordCompletion(verdict, goal: "Read the window", snapshot: id); Issue.record("Stopped tasks cannot issue proof") }
    catch { #expect(error.localizedDescription.contains("stopped")) }
}
