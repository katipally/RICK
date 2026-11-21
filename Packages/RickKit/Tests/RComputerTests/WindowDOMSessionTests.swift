import Foundation
import Testing
@testable import RChat
@testable import RComputer

private actor WindowDOMFixture: DesktopDriverCalling {
    var calls: [(String, [String: JSONValue])] = []
    var failClick = false
    var closed = false
    var partial = false
    func setFailClick() { failClick = true }
    func setPartial() { partial = true }
    func call(_ name: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        calls.append((name, args))
        let data: JSONValue
        if name == "get_browser_state", args["target_id"] == nil {
            data = .object(["binding_quality": .string("exact"), "target_id": .string("target-1"),
                "tabs": .array([.object(["tab_id": .string("tab-1")])])])
        } else if name == "get_browser_state" {
            data = .object(["target_id": .string("target-1"), "tab_id": .string("tab-1"),
                "snapshot": .object(["id": .string("p1"), "format": .string("semantic_v2"), "complete": .bool(!partial)]),
                "page": .object(["url": .string("https://fixture.test/done"), "title": .string("Fixture complete")]),
                "content_refs": .array([]),
                "refs": .array([.object(["ref": .string("p1:0"), "name": .string("Continue"), "role": .string("button"), "visibility": .string("in_viewport")])])])
        } else if name == "browser_click", failClick {
            return .object(["isError": .bool(true), "content": .array([.object(["text": .string("stale document")])])])
        } else { data = .object(["status": .string("ok"), "effect": .string("unverifiable")]) }
        return .object(["structuredContent": data])
    }
    func close() { closed = true }
}

@Test(.disabled("Chunk D: window_dom and verify_window_dom are replaced by the driver's browser tools")) @MainActor func windowDOMVerificationUsesFreshReadConsumesOldRefsAndUnlocksRecovery() async throws {
    let fixture = WindowDOMFixture(); let session = windowDOM(fixture)
    _ = try await session.execute(args("bind"))
    _ = try await session.execute(args("inspect"))
    let budget = WorkerToolBudget(limit: 12); budget.requiresObservation = true
    let tool = WorkerTool(base: WindowDOMVerificationTool(session: session), budget: budget)
    let arguments = WindowDOMVerificationArguments(targetID: "target-1", tabID: "tab-1", expectedURL: "https://fixture.test/done", attribute: "title", name: "", role: "", expected: "Fixture complete")
    let receipt = try await tool.call(arguments: arguments)
    #expect(receipt.satisfied && receipt.source == "window_dom" && receipt.context.contains("https://fixture.test/done"))
    #expect(!budget.requiresObservation && budget.freshEvidence().count == 1)
    #expect(await fixture.calls.filter { $0.0 == "get_browser_state" }.count == 3)
    do { _ = try await session.execute(args("click")); Issue.record("Verification supersedes old input refs") }
    catch { #expect(error.localizedDescription.contains("Inspect this tab")) }
    await fixture.setPartial()
    budget.requiresObservation = true
    do { _ = try await tool.call(arguments: arguments); Issue.record("Partial read cannot produce proof") }
    catch { #expect(error.localizedDescription.contains("complete snapshot")) }
    #expect(budget.requiresObservation && budget.freshEvidence().isEmpty)
    #expect(await fixture.calls.allSatisfy { $0.0 == "get_browser_state" })
}

@Test @MainActor func bindInspectAndVerifyAreFreeWhileAnActSpendsTheSharedBudget() async throws {
    let budget = ComputerBudget(calls: 1)
    let session = WindowDOMSession(client: WindowDOMFixture(), consent: AppConsent(approveAction: { _ in true }),
        budget: budget, trace: ToolTrace(), runningPID: { $0 == "com.fixture" ? 123 : nil })
    _ = try await session.execute(args("bind"))
    _ = try await session.execute(args("inspect"))
    _ = try await session.verify(WindowDOMVerificationArguments(targetID: "target-1", tabID: "tab-1", expectedURL: "https://fixture.test/done", attribute: "title", name: "", role: "", expected: "Fixture complete"))
    _ = try await session.execute(args("inspect"))
    #expect(!budget.exhausted)
    _ = try await session.execute(args("click"))
    #expect(budget.exhausted)
}

@Test @MainActor func windowDOMVerificationRefusesUnknownCapabilitiesAndRestartedBrowsers() async throws {
    let fixture = WindowDOMFixture(); let session = windowDOM(fixture)
    let arguments = WindowDOMVerificationArguments(targetID: "unknown", tabID: "tab-1", expectedURL: "https://fixture.test/done", attribute: "url", name: "", role: "", expected: "https://fixture.test/done")
    do { _ = try await session.verify(arguments); Issue.record("Unknown capability cannot be read") }
    catch { #expect(error.localizedDescription.contains("stale browser/tab")) }
    #expect(await fixture.calls.isEmpty)
    var pid: Int32 = 123
    let restarting = WindowDOMSession(client: fixture, consent: AppConsent(approveAction: { _ in true }),
        budget: ComputerBudget(), trace: ToolTrace(), runningPID: { _ in pid })
    _ = try await restarting.execute(args("bind"))
    pid = 456
    var boundArgs = arguments; boundArgs.targetID = "target-1"
    do { _ = try await restarting.verify(boundArgs); Issue.record("Restarted PID must invalidate bindings") }
    catch { #expect(error.localizedDescription.contains("stale browser/tab")) }
    #expect(await fixture.calls.count == 1)
    session.finish()
    do { _ = try await session.verify(arguments); Issue.record("Stopped session cannot issue receipts") }
    catch { #expect(error.localizedDescription.contains("session ended")) }
}

@MainActor private func windowDOM(_ fixture: WindowDOMFixture) -> WindowDOMSession {
    WindowDOMSession(client: fixture, consent: AppConsent(approveAction: { _ in true }),
        budget: ComputerBudget(), trace: ToolTrace(), runningPID: { $0 == "com.fixture" ? 123 : nil })
}
private func args(_ operation: String, target: String = "target-1", tab: String = "tab-1", ref: String = "p1:0", text: String = "") -> WindowDOMArguments {
    WindowDOMArguments(operation: operation, bundleID: "com.fixture", windowID: 42, targetID: target, tabID: tab, ref: ref, text: text)
}

@Test @MainActor func windowDOMRequiresExactIssuedTabAndFreshRefsAfterEachInput() async throws {
    let fixture = WindowDOMFixture(); let session = windowDOM(fixture)
    _ = try await session.execute(args("bind"))
    do { _ = try await session.execute(args("inspect", tab: "invented")); Issue.record("Unknown tab must fail") }
    catch { #expect(error.localizedDescription.contains("stale browser/tab capability")) }
    _ = try await session.execute(args("inspect"))
    do { _ = try await session.execute(args("click", ref: "invented")); Issue.record("Unknown ref must fail") }
    catch { #expect(error.localizedDescription.contains("exact ref")) }
    let result = try await session.execute(args("click"))
    #expect(result.contains("does not prove task success"))
    do { _ = try await session.execute(args("click")); Issue.record("Consumed snapshot cannot replay") }
    catch { #expect(error.localizedDescription.contains("Inspect this tab")) }
    let clicks = await fixture.calls.filter { $0.0 == "browser_click" }
    #expect(clicks.count == 1)
    #expect(clicks[0].1["delivery_mode"] == nil)
    #expect(clicks[0].1["input_route"] == .string("dom_event"))
}

@Test @MainActor func windowDOMInvalidatesRefsEvenWhenAnInputFails() async throws {
    let fixture = WindowDOMFixture(); let session = windowDOM(fixture)
    _ = try await session.execute(args("bind"))
    _ = try await session.execute(args("inspect"))
    await fixture.setFailClick()
    do { _ = try await session.execute(args("click")); Issue.record("Expected stale-document refusal") }
    catch { #expect(error.localizedDescription == "stale document") }
    do { _ = try await session.execute(args("click")); Issue.record("Failed input must consume refs") }
    catch { #expect(error.localizedDescription.contains("Inspect this tab")) }
    #expect(await fixture.calls.filter { $0.0 == "browser_click" }.count == 1)
}

@Test @MainActor func windowDOMRejectsScriptURLsAndNeverPreparesAnExistingProfile() async throws {
    let fixture = WindowDOMFixture(); let session = windowDOM(fixture)
    _ = try await session.execute(args("open"))
    let prepare = try #require(await fixture.calls.first)
    #expect(prepare.0 == "browser_prepare")
    #expect(prepare.1["profile"]?["mode"] == .string("isolated_new"))
    #expect(prepare.1["strategy"] == nil)
    _ = try await session.execute(args("bind"))
    _ = try await session.execute(args("inspect"))
    for url in ["javascript:alert(1)", "file:///tmp/private", "https://user:password@example.com"] {
        do { _ = try await session.execute(args("navigate", text: url)); Issue.record("Unexpected URL accepted") }
        catch { #expect(error.localizedDescription.contains("HTTP(S)")) }
    }
    #expect(await fixture.calls.filter { $0.0 == "browser_navigate" }.isEmpty)
    session.finish()
    do { _ = try await session.execute(args("inspect")); Issue.record("Ended browser must fail") }
    catch { #expect(error.localizedDescription.contains("session ended")) }
}
