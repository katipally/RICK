import ApplicationServices
import FoundationModels
import Foundation
import os
import RHome
import Testing
@testable import RChat
@testable import RComputer
import RTestSupport

// MARK: Signature

@Suite struct WindowSignatureTests {
    private let bounds = CGRect(x: 40, y: 40, width: 800, height: 600)

    private func app(_ content: [FakeAXNode], extra: [FakeAXNode] = []) -> FakeAXNode {
        FakeAXNode(kAXApplicationRole, frame: nil, [FakeAXNode(kAXMenuBarRole, "Menu")] + [FakeAXNode(kAXWindowRole, "Main", frame: bounds, content)] + extra)
    }

    private func signature(_ root: FakeAXNode, budget: WalkBudget = WalkBudget(seconds: 5, maxNodes: WindowSignature.maxNodes)) -> UInt64? {
        WindowSignature.signature(of: root, window: bounds, budget: budget)
    }

    @Test func digitChurnAndSmallJitterAreNotAChange() throws {
        let still = try #require(signature(app([FakeAXNode(kAXStaticTextRole, "3 unread, 9:59", frame: CGRect(x: 104, y: 48, width: 80, height: 32), value: "3 unread, 9:59")])))
        let ticking = try #require(signature(app([FakeAXNode(kAXStaticTextRole, "12 unread, 10:00", frame: CGRect(x: 106, y: 46.5, width: 81.5, height: 33), value: "12 unread, 10:00")])))
        #expect(still == ticking)
    }

    @Test func aChangedLabelAMovedControlAndAToggleAreAChange() throws {
        func one(_ title: String = "Send", at x: CGFloat = 104, value: String = "0", role: String = kAXCheckBoxRole) -> UInt64? {
            signature(app([FakeAXNode(role, title, frame: CGRect(x: x, y: 48, width: 80, height: 32), value: value)]))
        }
        let base = try #require(one())
        #expect(one("Sent") != base)
        #expect(one(at: 140) != base)
        #expect(one(value: "1") != base)
        #expect(signature(app([])) != base)
    }

    @Test func textTypedIntoAFieldIsAChangeEvenWhenItIsOnlyDigits() throws {
        func field(_ value: String) -> UInt64? { signature(app([FakeAXNode(kAXTextFieldRole, "Amount", frame: CGRect(x: 104, y: 48, width: 160, height: 32), value: value)])) }
        let empty = try #require(field(""))
        #expect(empty != field("42"))
    }

    @Test func aSecureFieldCountsByItsRoleAlone() throws {
        func secure(_ title: String, _ value: String) -> UInt64? {
            signature(app([FakeAXNode(kAXTextFieldRole, title, frame: CGRect(x: 104, y: 48, width: 160, height: 32), value: value, subrole: kAXSecureTextFieldSubrole)]))
        }
        let hidden = try #require(secure("Password", ""))
        #expect(hidden == secure("Passphrase", "hunter2"))
    }

    @Test func theMenuBarAndOtherWindowsContentAreLeftOutButANewWindowIsSeen() throws {
        let base = try #require(signature(app([fakeButton("Go", CGRect(x: 104, y: 48, width: 80, height: 32))])))
        let menuChanged = FakeAXNode(kAXApplicationRole, frame: nil, [
            FakeAXNode(kAXMenuBarRole, "Other menu"), FakeAXNode(kAXWindowRole, "Main", frame: bounds, [fakeButton("Go", CGRect(x: 104, y: 48, width: 80, height: 32))]),
        ])
        #expect(signature(menuChanged) == base)
        let side = FakeAXNode(kAXWindowRole, "Side", frame: CGRect(x: 900, y: 40, width: 200, height: 200), [fakeButton("Hidden", CGRect(x: 904, y: 48, width: 80, height: 32))])
        let withSide = try #require(signature(app([fakeButton("Go", CGRect(x: 104, y: 48, width: 80, height: 32))], extra: [side])))
        #expect(withSide != base)
        side.kids = [fakeButton("Different", CGRect(x: 904, y: 48, width: 80, height: 32))]
        #expect(signature(app([fakeButton("Go", CGRect(x: 104, y: 48, width: 80, height: 32))], extra: [side])) == withSide)
    }

    @Test func aWalkThatRanOutOfTimeHasNoSignatureAndOneThatRanOutOfNodesStillDoes() throws {
        let many = app((0..<40).map { fakeButton("B\($0)", CGRect(x: 104, y: 48 + CGFloat($0) * 40, width: 80, height: 32)) })
        #expect(signature(many, budget: WalkBudget(seconds: 0)) == nil)
        let cut = try #require(signature(many, budget: WalkBudget(seconds: 5, maxNodes: 10)))
        #expect(cut == signature(many, budget: WalkBudget(seconds: 5, maxNodes: 10)))
    }

    @Test func masksEachRunOfDigitsOnce() {
        #expect(WindowSignature.masked("Page 9 of 120, 3.5 MB") == "Page # of #, #.# MB")
    }

    @Test func aGlanceOfTheSameImageHashesTheSameAndAnotherDoesNot() throws {
        func image(_ gray: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            return try #require(context.makeImage())
        }
        let dark = try #require(WindowSignature.luminanceHash(of: try image(0.2)))
        #expect(dark == WindowSignature.luminanceHash(of: try image(0.2)))
        #expect(dark != WindowSignature.luminanceHash(of: try image(0.8)))
    }
}

// MARK: Settling

/// Answers each read from a script, repeating its last answer once it runs out.
private final class Script: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (trees: [UInt64?](), pixels: [UInt64?](), treeReads: 0, pixelReads: 0))
    init(trees: [UInt64?] = [1], pixels: [UInt64?] = [1]) { lock.withLock { $0.trees = trees; $0.pixels = pixels } }
    var treeReads: Int { lock.withLock { $0.treeReads } }
    var pixelReads: Int { lock.withLock { $0.pixelReads } }
    func set(trees: [UInt64?]? = nil, pixels: [UInt64?]? = nil) { lock.withLock { if let trees { $0.trees = trees }; if let pixels { $0.pixels = pixels } } }
    var sources: ActSettle.Sources {
        ActSettle.Sources(
            tree: { [self] _, _ in lock.withLock { $0.treeReads += 1; return $0.trees.count > 1 ? $0.trees.removeFirst() : $0.trees[0] } },
            pixels: { [self] _ in lock.withLock { $0.pixelReads += 1; return $0.pixels.count > 1 ? $0.pixels.removeFirst() : $0.pixels[0] } })
    }
}

private final class SettleClock: Sendable {
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
    private let start = ContinuousClock.now
    var now: ContinuousClock.Instant { start.advanced(by: offset.withLock { $0 }) }
    func advance(_ by: Duration) { offset.withLock { $0 += by } }
}

/// A clock of its own that only a pause moves, so a poll costs its interval however busy the machine is.
private func quick(fresh: Duration = .seconds(60)) -> ActSettle.Timing {
    let clock = SettleClock()
    return ActSettle.Timing(interval: .milliseconds(1), limit: .milliseconds(60), fresh: fresh, now: { clock.now }, pause: { clock.advance($0) })
}
private let aim = ActSettle.Target(pid: 1, window: 3, glances: true, pixelAct: false)

@MainActor @Suite struct ActSettleTests {
    @Test func aChangedTreeSettlesAsChangedWithoutAGlance() async {
        let script = Script(trees: [1, 2, 3, 3])
        let settle = ActSettle(sources: script.sources, timing: quick())
        await settle.prepare(aim)
        let note = await settle.settle(aim)
        #expect(note?.hasPrefix("Settled after ") == true && note?.hasSuffix("ms; the window changed.") == true, Comment(rawValue: note ?? "nil"))
        #expect(script.pixelReads == 1)
    }

    @Test func anUnchangedTreeAndGlanceSaysNothingChanged() async {
        let settle = ActSettle(sources: Script().sources, timing: quick())
        await settle.prepare(aim)
        let note = await settle.settle(aim)
        #expect(note?.hasSuffix("ms; nothing in the window changed, the act may have missed.") == true, Comment(rawValue: note ?? "nil"))
    }

    @Test func anUnchangedTreeWithAChangedGlanceIsAChange() async {
        let script = Script(pixels: [1, 2])
        let settle = ActSettle(sources: script.sources, timing: quick())
        await settle.prepare(aim)
        #expect(await settle.settle(aim)?.hasSuffix("ms; the window changed.") == true)
    }

    @Test func aWindowThatNeverStopsChangingTimesOutAndSaysSo() async {
        let script = Script(trees: Array(1...100).map(UInt64.init))
        let settle = ActSettle(sources: script.sources, timing: quick())
        await settle.prepare(aim)
        let note = await settle.settle(aim)
        #expect(note?.hasPrefix("Still changing after ") == true && note?.contains("had not settled") == true, Comment(rawValue: note ?? "nil"))
        #expect(script.pixelReads == 1, "the glance of the baseline only")
        #expect(script.treeReads < 100)
    }

    @Test func aPixelActNeedsAGlanceToSayItChangedNothing() async {
        let target = ActSettle.Target(pid: 1, window: 3, glances: false, pixelAct: true)
        let settle = ActSettle(sources: Script().sources, timing: quick())
        await settle.prepare(target)
        #expect(await settle.settle(target) == nil)
        let seen = ActSettle.Target(pid: 1, window: 3, glances: true, pixelAct: true)
        let glancing = ActSettle(sources: Script().sources, timing: quick())
        await glancing.prepare(seen)
        #expect(await glancing.settle(seen)?.hasSuffix("the act may have missed.") == true)
    }

    @Test func aSensitiveAppIsNeverGlancedAt() async {
        let script = Script()
        let target = ActSettle.Target(pid: 1, window: 3, glances: false, pixelAct: false)
        let settle = ActSettle(sources: script.sources, timing: quick())
        await settle.prepare(target)
        _ = await settle.settle(target)
        #expect(script.pixelReads == 0)
    }

    @Test func noReadingBeforeTheActMeansNothingIsSaid() async {
        let script = Script(trees: [nil])
        let settle = ActSettle(sources: script.sources, timing: quick())
        await settle.prepare(aim)
        #expect(await settle.settle(aim) == nil)
        #expect(await ActSettle(sources: Script().sources, timing: quick()).settle(aim) == nil)
    }

    @Test func aFreshReadingFromTheLastSettleIsReusedAndAStaleOneIsNot() async {
        let script = Script()
        let settle = ActSettle(sources: script.sources, timing: quick())
        await settle.prepare(aim)
        _ = await settle.settle(aim)
        let reads = script.treeReads
        await settle.prepare(aim)
        #expect(script.treeReads == reads)
        settle.forget(pid: 1)
        await settle.prepare(aim)
        #expect(script.treeReads == reads + 1)
        let stale = Script()
        let impatient = ActSettle(sources: stale.sources, timing: quick(fresh: .zero))
        await impatient.prepare(aim)
        await impatient.prepare(aim)
        #expect(stale.treeReads == 2)
    }
}

// MARK: Through the gate

@MainActor private final class Asked: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .allowOnce }
}

@MainActor private final class Rows {
    private(set) var verbs: [String] = []
    var audit: DriverTurnGate.Audit { { [self] action, _, _ in verbs.append(action); return { _ in } } }
}

private let apps: [pid_t: (bundleID: String, name: String)] = [1: ("com.t.alpha", "Alpha"), 2: ("com.1password.1password", "1Password")]

private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

@MainActor private struct Rig {
    let gate: DriverTurnGate
    let rows = Rows()
    let script: Script

    init(script: Script = Script(), sees: Bool = true, controlOn: Bool = true, readOnly: Bool = false, calls: Int = ComputerBudget.callLimit) throws {
        self.script = script
        let file = ConfigFile(url: TestScratch.url("rick-settle-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try file.update { $0.approvalMode = .auto; $0.appControl = controlOn }
        let approver = Approver(settings: file, presenter: Asked(), sessionPass: .declined)
        let consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true),
                                 approveSensitive: approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true), controlOn: { controlOn })
        gate = DriverTurnGate(consent: consent, budget: ComputerBudget(calls: calls), audit: rows.audit, status: ComputerUseStatus(), awake: DisplayAwake(), readOnly: readOnly, taskID: nil, controlOn: { controlOn },
                              running: { apps[$0] }, panes: { _ in [] }, seesImages: { sees }, settle: ActSettle(sources: script.sources, timing: quick()),
                              takeover: Takeover(control: TaskControl(), host: DriverHost(), listens: { false }))
    }

    /// The gate, the driver's reply and the refiner, in the order a tool runs them. Returns the arguments the driver would get and the result the model would read.
    func run(_ tool: String, _ arguments: String, reply: String = #"{"structuredContent":{"effect":"confirmed"}}"#) async throws -> (sent: JSONValue, result: JSONValue) {
        let sent = try await gate.before(tool, try json(arguments))
        let result = try json(reply)
        await gate.after(tool, try json(arguments), result)
        return (sent, await gate.refine(tool, sent, result))
    }
}

private func lines(_ result: JSONValue) -> [String] { (result["content"]?.array ?? []).compactMap { $0["text"]?.string } }

@MainActor private func windowRead(rows: Int, window: Int = 7, pid: Int = 1, picture: Bool = true) -> String {
    let elements = (0..<rows).map { #"{"element_token":"s1:\#($0)","role":"AXButton","label":"B\#($0)"}"# }.joined(separator: ",")
    let image = picture ? #",{"type":"image","data":"QUJD","mimeType":"image/png"}"# : ""
    return #"{"content":[{"type":"text","text":"read"}\#(image)],"structuredContent":{"snapshot_id":"s1","pid":\#(pid),"window_id":\#(window),"elements":[\#(elements)]}}"#
}

@MainActor
struct DriverSettleTests {
    @Test func anActThatWorkedEndsWithWhatItChangedAndKeepsItsVerdict() async throws {
        let rig = try Rig(script: Script(trees: [1, 2, 2]))
        let (_, result) = try await rig.run("click", #"{"pid":1,"window_id":3,"element_token":"s1:7"}"#)
        #expect(lines(result).last?.hasSuffix("ms; the window changed.") == true)
        #expect(DriverRender.fields(of: result)["effect"]?.string == "confirmed")
    }

    @Test func aBatchIsJudgedByItsFirstSettledStepAndAKeyIsPinnedToItsApp() async throws {
        let rig = try Rig()
        let (sent, result) = try await rig.run("run_steps", #"{"window_id":3,"steps":[{"tool":"scroll","args":{"pid":1,"direction":"down"}},{"tool":"press_key","args":{"pid":1,"key":"a"}}]}"#)
        #expect(sent["window_id"]?.int == 3 && lines(result).last?.contains("Settled after") == true)
        #expect(rig.script.treeReads >= 3)
    }

    @Test func aRefusedOrFailedActIsNotMeasuredOrPolled() async throws {
        let off = try Rig(script: Script(), controlOn: false)
        await #expect(throws: ChatError.self) { _ = try await off.run("click", #"{"pid":1,"window_id":3,"x":1,"y":1}"#) }
        #expect(off.script.treeReads == 0 && off.script.pixelReads == 0)

        let readOnly = try Rig(readOnly: true)
        await #expect(throws: DriverRefusal.self) { _ = try await readOnly.run("type_text", #"{"pid":1,"window_id":3,"text":"a"}"#) }
        #expect(readOnly.script.treeReads == 0)

        let rig = try Rig()
        let refused = try await rig.run("click", #"{"pid":1,"window_id":3,"x":1,"y":1}"#, reply: #"{"isError":true,"structuredContent":{"effect":"refused","code":"background_occluded"}}"#)
        let polled = rig.script.treeReads
        #expect(lines(refused.result).isEmpty && polled == 1, "only the baseline before the call, no polling after")
    }

    @Test func aReadAndASensitiveAppAreNeverSettled() async throws {
        let rig = try Rig()
        let (_, read) = try await rig.run("get_window_state", #"{"pid":1,"window_id":3}"#)
        #expect(lines(read).isEmpty && rig.script.treeReads == 0)
        let vault = try Rig()
        let (_, result) = try await vault.run("click", #"{"pid":2,"window_id":4,"element_token":"s1:1"}"#)
        #expect(vault.script.pixelReads == 0 && lines(result).last?.contains("Settled after") == true)
    }

    // MARK: Lean reads

    @Test func aModelThatCannotSeeGetsNoScreenshotAndIsToldWhy() async throws {
        let rig = try Rig(sees: false)
        let (sent, result) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 3, picture: false))
        #expect(sent["include_screenshot"] == .bool(false))
        #expect(lines(result).last?.contains("reads text only") == true)
    }

    @Test func anExplicitScreenshotFlagIsNeverOverridden() async throws {
        let rig = try Rig(sees: false)
        for arguments in [#"{"pid":1,"window_id":7,"include_screenshot":true}"#, #"{"pid":1,"window_id":7,"include_screenshot":false}"#, #"{"pid":1,"window_id":7,"screenshot_out_file":"/tmp/x.png"}"#,
                          #"{"pid":1,"window_id":7,"include_accessibility_tree":false}"#] {
            let (sent, result) = try await rig.run("get_window_state", arguments, reply: windowRead(rows: 3))
            #expect(sent == (try json(arguments)), Comment(rawValue: arguments))
            #expect(!lines(result).contains { $0.hasPrefix("Screenshot omitted") })
        }
    }

    @Test func aQueryAfterARichReadNeedsNoPictureButOnlyAfterAFullReadOfFortyLabelledRows() async throws {
        let rig = try Rig(script: Script(pixels: [1, 2, 3, 4, 5, 6, 7, 8]))
        _ = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 39))
        var (sent, _) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7,"query":"Save"}"#, reply: windowRead(rows: 2))
        #expect(sent["include_screenshot"] == nil, "39 rows is not rich")
        _ = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 40))
        var result: JSONValue
        (sent, result) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7,"query":"Save"}"#, reply: windowRead(rows: 2, picture: false))
        #expect(sent["include_screenshot"] == .bool(false) && lines(result).last?.contains("already listed its controls") == true)
        (sent, _) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 40))
        #expect(sent["include_screenshot"] == nil, "no query, and the window looks different")
        (sent, _) = try await rig.run("get_window_state", #"{"pid":1,"window_id":8,"query":"Save"}"#, reply: windowRead(rows: 2, window: 8))
        #expect(sent["include_screenshot"] == nil, "another window has no rows on record")
    }

    @Test func aWindowThatLooksTheSameAsWhenTheModelLastSawItGoesWithoutAPicture() async throws {
        let rig = try Rig(script: Script(pixels: [5]))
        let (first, _) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 3))
        #expect(first["include_screenshot"] == nil, "nothing on record yet")
        let (sent, result) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 3, picture: false))
        #expect(sent["include_screenshot"] == .bool(false) && lines(result).last == LeanRead.Reason.unchanged.line)
        rig.script.set(pixels: [6])
        let (changed, again) = try await rig.run("get_window_state", #"{"pid":1,"window_id":7}"#, reply: windowRead(rows: 3))
        #expect(changed["include_screenshot"] == nil && !lines(again).contains { $0.hasPrefix("Screenshot omitted") })
    }

    @Test func aSensitiveAppsWindowIsNeverGlancedAt() async throws {
        let rig = try Rig()
        _ = try await rig.run("get_window_state", #"{"pid":2,"window_id":9}"#, reply: windowRead(rows: 3, window: 9, pid: 2))
        let (sent, _) = try await rig.run("get_window_state", #"{"pid":2,"window_id":9}"#, reply: windowRead(rows: 3, window: 9, pid: 2))
        #expect(rig.script.pixelReads == 0 && sent["include_screenshot"] == nil)
    }
}

// MARK: Raising a covered window

/// Answers each call from `reply`, in order of arrival, and keeps what it was asked.
private final class Scripted: DriverBackend {
    private let state = OSAllocatedUnfairLock(initialState: (asked: [(name: String, arguments: JSONValue)](), replies: [String: [JSONValue]]()))
    init(_ replies: [String: [String]]) {
        state.withLock { $0.replies = replies.mapValues { $0.map { try! JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } } }
    }
    var asked: [(name: String, arguments: JSONValue)] { state.withLock { $0.asked } }
    var names: [String] { asked.map(\.name) }
    func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        state.withLock { state in
            state.asked.append((name, arguments))
            let queue = state.replies[name] ?? []
            return queue.count > 1 ? state.replies[name]!.removeFirst() : queue.first ?? .object(["structuredContent": .object(["effect": .string("confirmed")])])
        }
    }
    func cancel() async {}
    func stop() async {}
}

private let occluded = #"{"isError":true,"content":[{"type":"text","text":"covered"}],"structuredContent":{"code":"background_occluded","pid":1}}"#
private let occludedResult = try! json(occluded)
private let worked = #"{"content":[{"type":"text","text":"clicked"}],"structuredContent":{"effect":"confirmed"}}"#

@MainActor
struct DriverReraiseTests {
    private func click(_ backend: Scripted, rig: Rig? = nil) throws -> DriverTool {
        let host = DriverHost(backend: backend)
        guard let rig else { return try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host).first) }
        let hooks = rig.gate.hooks
        return try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, gate: hooks.gate, after: hooks.after, refine: hooks.refine, locate: hooks.locate).first)
    }

    private func run(_ tool: DriverTool, _ arguments: String) async throws -> JSONValue { try await tool.run(try json(arguments)) }

    @Test func aCoveredBackgroundClickIsRaisedAndRetriedOnceWithItsDeliveryModeKept() async throws {
        let backend = Scripted(["click": [occluded, worked]])
        let result = try await run(try click(backend), #"{"pid":1,"window_id":3,"x":4,"y":5,"delivery_mode":"background"}"#)
        #expect(backend.names == ["click", "bring_to_front", "click"])
        #expect(backend.asked[1].arguments["pid"]?.int == 1 && backend.asked[1].arguments["window_id"]?.int == 3 && backend.asked[1].arguments["session"]?.string == "s")
        #expect(backend.asked[0].arguments == backend.asked[2].arguments && backend.asked[2].arguments["delivery_mode"]?.string == "background")
        #expect(lines(result) == ["clicked", "Rick raised the window and retried."])
        #expect(DriverRender.fields(of: result)["effect"]?.string == "confirmed")
    }

    @Test func aRaiseThatFailsLeavesTheFirstResultAsItWas() async throws {
        let backend = Scripted(["click": [occluded], "bring_to_front": [#"{"isError":true,"structuredContent":{"effect":"failed"}}"#]])
        let result = try await run(try click(backend), #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(backend.names == ["click", "bring_to_front"])
        #expect(result == occludedResult)
    }

    @Test func aRetryThatFailsAgainIsNotRepeatedAndTheFirstResultStands() async throws {
        let backend = Scripted(["click": [occluded, occluded.replacingOccurrences(of: "background_occluded", with: "target_occluded")]])
        let result = try await run(try click(backend), #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(backend.names == ["click", "bring_to_front", "click"])
        #expect(result == occludedResult)
    }

    @Test func aTargetOccludedRefusalIsRaisedToo() async throws {
        let refusal = #"{"isError":true,"structuredContent":{"code":"target_occluded","effect":"refused","pid":1}}"#
        let backend = Scripted(["click": [refusal, worked]])
        let result = try await run(try click(backend), #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(backend.names == ["click", "bring_to_front", "click"] && lines(result).last == "Rick raised the window and retried.")
    }

    @Test func aForegroundCallOrOneWithoutAnAppOrAnotherRefusalIsNotRetried() async throws {
        for arguments in [#"{"pid":1,"window_id":3,"x":4,"y":5,"delivery_mode":"foreground"}"#, #"{"window_id":3,"x":4,"y":5}"#, #"{"element_token":"s1:0"}"#] {
            let backend = Scripted(["click": [occluded, worked]])
            let result = try await run(try click(backend), arguments)
            #expect(backend.names == ["click"] && result == occludedResult, Comment(rawValue: arguments))
        }
        let other = Scripted(["click": [#"{"isError":true,"structuredContent":{"code":"element_not_found"}}"#, worked]])
        _ = try await run(try click(other), #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(other.names == ["click"])
    }

    @Test func aCallWithOnlyAnElementTokenIsRaisedByTheAppAndWindowItsSnapshotWasReadOf() async throws {
        let rig = try Rig()
        await rig.gate.after("get_window_state", .object([:]), try json(windowRead(rows: 1, window: 7, pid: 1)))
        let backend = Scripted(["click": [occluded, worked]])
        let result = try await run(try click(backend, rig: rig), #"{"element_token":"s1:0","delivery_mode":"background"}"#)
        #expect(backend.names == ["click", "bring_to_front", "click"])
        #expect(backend.asked[1].arguments["pid"]?.int == 1 && backend.asked[1].arguments["window_id"]?.int == 7)
        #expect(backend.asked[2].arguments["delivery_mode"]?.string == "background" && lines(result).prefix(2).last == "Rick raised the window and retried.")

        let appOnly = Scripted(["click": [occluded, worked]])
        _ = try await run(try click(appOnly), #"{"pid":1,"x":4,"y":5}"#)
        #expect(appOnly.names == ["click", "bring_to_front", "click"] && appOnly.asked[1].arguments["window_id"] == nil, "the window is optional to bring_to_front")
    }

    @Test func theRaiseAndTheRetryGoThroughTheSameGateAsTheModelsCalls() async throws {
        let rig = try Rig()
        let backend = Scripted(["click": [occluded, worked]])
        _ = try await run(try click(backend, rig: rig), #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(rig.rows.verbs == ["click", "window", "click"], "each call is audited")

        let tight = try Rig(calls: 2)
        let limited = Scripted(["click": [occluded, worked]])
        let result = try await run(try click(limited, rig: tight), #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(limited.names == ["click", "bring_to_front"] && result == occludedResult, "the budget refuses the retry, so the first result stands")

        let off = try Rig()
        let denied = Scripted(["click": [occluded, worked]])
        let gate = off.gate.hooks
        let selective = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: DriverHost(backend: denied), gate: { tool, arguments in
            if tool == "bring_to_front" { throw DriverRefusal(code: "protected_target", message: "no") }
            return try await gate.gate(tool, arguments)
        }).first)
        let kept = try await run(selective, #"{"pid":1,"window_id":3,"x":4,"y":5}"#)
        #expect(kept == occludedResult && denied.names == ["click"])
    }

    @Test func theRefinerSeesTheArgumentsTheGateLetThroughAndOnlyAWorkingResult() async throws {
        let seen = OSAllocatedUnfairLock(initialState: [(String, JSONValue)]())
        let host = DriverHost(backend: Scripted(["click": [worked, #"{"isError":true,"structuredContent":{"effect":"failed"}}"#]]))
        let tool = try #require(try DriverToolCatalog.bundled.tools(named: ["click"], session: "s", host: host, gate: { _, arguments in
            .object((arguments.object ?? [:]).merging(["pid": .number(9)]) { $1 })
        }, refine: { name, arguments, result in seen.withLock { $0.append((name, arguments)) }; return result }).first)
        _ = try await run(tool, #"{"x":4,"y":5}"#)
        _ = try await run(tool, #"{"x":4,"y":5}"#)
        let calls = seen.withLock { $0 }
        #expect(calls.count == 1 && calls[0].0 == "click" && calls[0].1["pid"]?.int == 9 && calls[0].1["session"] == nil)
    }
}
