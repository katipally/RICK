import Foundation
import Testing
@testable import RChat
@testable import RComputer

private func snapshot(_ id: UInt32, pid: pid_t = 100, window: Int = 1, rows: Int = 2) -> ElementSnapshot {
    ElementSnapshot(id: id, pid: pid, windowID: window, elements: (0..<rows).map { FakeComputerElement("AXButton", "b\($0)", actions: ["AXPress"]) },
                    frames: Array(repeating: nil, count: rows))
}

private func code(_ resolution: TokenResolution) -> String? {
    guard case .refused(let reply) = resolution else { return nil }
    return CUADesktopDriver.refusalCode(reply)
}

@Test func tokensRoundTripAndRejectLookAlikes() {
    #expect(ElementToken.format(snapshot: 0x1234, row: 42) == "s00001234:42")
    let parsed = ElementToken.parse("s00001234:42")
    #expect(parsed?.snapshot == 0x1234 && parsed?.row == 42)
    for bad in ["", "x00001234:42", "s00001234", "s0000123:4", "s00001234:abc", "s00001234:-1", "s000012zz:1", "s00001234:", "s+0001234:1"] {
        #expect(ElementToken.parse(bad) == nil, "\(bad)")
    }
    #expect(SnapshotRow.isToken(ElementToken.format(snapshot: ElementToken.mint(), row: 7)), "the model-side parser accepts every minted token")
    #expect(ElementToken.mint() != ElementToken.mint())
}

@Test func aTokenResolvesToItsRowUntilItsWindowIsReadAgain() {
    var store = ComputerSessionStore()
    #expect(store.publish(snapshot(1), session: "a").isEmpty)
    guard case .element(let hit) = store.resolve(token: "s00000001:1", session: "a") else { Issue.record("a fresh token resolves"); return }
    #expect(hit.row == 1 && hit.snapshot.windowID == 1 && hit.token == "s00000001:1")
    #expect(store.publish(snapshot(2), session: "a") == [1], "a newer read of the same window retires the old snapshot")
    #expect(code(store.resolve(token: "s00000001:1", session: "a", pid: 100)) == "stale_element_token")
    #expect(code(store.resolve(token: "s00000002:5", session: "a")) == "invalid_element_token", "a row past the snapshot is refused, not clamped")
    #expect(code(store.resolve(token: "s00000002:0", session: "a", window: 9)) == "conflicting_element_target")
    #expect(code(store.resolve(token: "Save", session: "a")) == "invalid_element_token")
}

@Test func aStaleRefusalNamesTheSnapshotsThatAreCurrent() {
    var store = ComputerSessionStore()
    _ = store.publish(snapshot(1, window: 1), session: "a")
    _ = store.publish(snapshot(2, window: 2), session: "a")
    guard case .refused(let reply) = store.resolve(token: "s000000ff:0", session: "a", pid: 100) else { Issue.record("unknown id is stale"); return }
    let report = ActionReport(reply)
    #expect(report.isStale && report.outcome == .refused && report.next == "look again")
    #expect(reply["structuredContent"]?["current_snapshots"]?.array?.count == 2)
    #expect(report.message.contains("s00000001 (window 1)") && report.message.contains("s00000002 (window 2)"))
}

@Test func windowsKeepSeparateSnapshotsAndAProcessKeepsAtMostEight() {
    var store = ComputerSessionStore()
    var retired: [UInt32] = []
    for window in 1...10 { retired += store.publish(snapshot(UInt32(window), window: window), session: "a") }
    #expect(retired == [1, 2], "the oldest two fell out of the eight-snapshot lane")
    #expect(store.current(pid: 100, session: "a").map(\.windowID) == Array(3...10))
    #expect(code(store.resolve(token: "s00000003:0", session: "a")) == nil)
    #expect(store.publish(snapshot(11, pid: 200, window: 1), session: "a").isEmpty, "another process has its own lane")
}

@Test func endingASessionDropsItsTokensAndLeavesOthers() {
    var store = ComputerSessionStore()
    _ = store.publish(snapshot(1), session: "a")
    _ = store.publish(snapshot(2, pid: 200), session: "b")
    #expect(store.end("a") && !store.end("a"))
    #expect(code(store.resolve(token: "s00000001:0", session: "a")) == "stale_element_token")
    #expect(code(store.resolve(token: "s00000002:0", session: "b")) == nil)
    #expect(code(store.resolve(token: "s00000002:0", session: "a")) == nil, "a token names its snapshot, so it still resolves from a call that carries another label")
}

@Test func sessionsAreBoundedAndTheLeastRecentlyUsedGoesFirst() {
    var store = ComputerSessionStore()
    for index in 0..<ComputerSessionStore.sessionLimit { _ = store.publish(snapshot(UInt32(index + 1)), session: "s\(index)") }
    _ = store.publish(snapshot(1000, pid: 7), session: "s0")
    _ = store.publish(snapshot(2000, pid: 8), session: "new")
    #expect(store.labels.count == ComputerSessionStore.sessionLimit)
    #expect(!store.labels.contains("s1") && store.labels.contains("s0") && store.labels.contains("new"))
}

@Test func readMemoryIsBoundedPerWindowAndExpires() {
    var store = ComputerSessionStore()
    let key = ViewKey(query: nil, maxElements: 250, maxDepth: nil)
    let start = ContinuousClock.now
    for id in 1...(ComputerSessionStore.readsPerWindow + 3) {
        store.remember(ReadMemory(id: UInt32(id), pid: 1, windowID: 1, key: key, rows: [], at: start), session: "a")
    }
    #expect(store.read(1, session: "a", now: start) == nil && store.read(4, session: "a", now: start) != nil)
    #expect(store.latestRead(pid: 1, window: 1, key: key, excluding: 11, session: "a", now: start)?.id == 10)
    #expect(store.latestRead(pid: 1, window: 1, key: ViewKey(query: "x", maxElements: 250, maxDepth: nil), excluding: nil, session: "a", now: start) == nil, "a different view is not a baseline")
    let later = start + ComputerSessionStore.readLifetime + .seconds(1)
    #expect(store.read(11, session: "a", now: later) == nil)
}

@Test func capturesAreFoundByIdAndBounded() {
    var store = ComputerSessionStore()
    for index in 0..<(ComputerSessionStore.capturesPerSession + 2) {
        store.record(ComputerCapture(id: "c\(index)", pid: 1, windowID: index % 2, bounds: .zero, pixelSize: CGSize(width: 10, height: 10)), session: "a")
    }
    #expect(store.capture("c0", session: "a") == nil && store.capture("c2", session: "a") != nil)
    #expect(store.latestCapture(pid: 1, window: 0, session: "a")?.id == "c\(ComputerSessionStore.capturesPerSession)")
}

// MARK: Diff

private let before = """
- [0] AXWindow "Doc"
  - [1] AXTextField "Name" = "a" [id=name]
  - [2] AXButton "Save" [actions=[press]]
"""

private let after = """
- [0] AXWindow "Doc"
  - [1] AXTextField "Name" = "ab" [id=name]
  - [2] AXCheckBox "Pin" [actions=[press]]
  - [3] AXButton "Save" [actions=[press]]
"""

@Test func aDiffSeparatesAddedChangedRemovedAndShiftedRows() {
    let report = TreeDiff.compare(old: MarkdownRow.parse(before), new: MarkdownRow.parse(after))
    #expect(report.changed.map(\.text) == [#"[1] AXTextField "Name" = "ab" [id=name]"#], "the same control with a new value pairs up as changed")
    #expect(report.added.map(\.text) == [#"[2] AXCheckBox "Pin" [actions=[press]]"#])
    #expect(report.removed.isEmpty)
    #expect(report.reindexed == [ReindexRun(first: 2, last: 2, shift: 1)])
    let text = report.render(since: "s00000001", snapshot: "s00000002", focus: nil)
    #expect(text.hasPrefix("since s00000001: 1 added, 1 changed, 0 removed."))
    #expect(text.contains("\n+ [2] AXCheckBox") && text.contains("\n~ [1] AXTextField") && text.hasSuffix("reindexed: [2-2] -> [3-3]"))
}

@Test func anUnchangedTreeIsNoChangeAndNamesTheFocus() {
    let rows = MarkdownRow.parse(before)
    let report = TreeDiff.compare(old: rows, new: rows)
    #expect(report.isEmpty && report.reindexed.isEmpty)
    #expect(report.render(since: "s1", snapshot: "s2", focus: "[1] AXTextField \"Name\"").hasPrefix("no change since s1; focused element is [1] AXTextField \"Name\"."))
}

@Test func aRemovedRowIsReportedWithItsOldIndex() {
    let report = TreeDiff.compare(old: MarkdownRow.parse(after), new: MarkdownRow.parse(before))
    #expect(report.removed.map(\.index) == [2] && report.added.isEmpty)
    #expect(report.changed.map(\.index) == [1])
    #expect(report.reindexed == [ReindexRun(first: 3, last: 3, shift: -1)])
}

@Test func equalRowsPairInOrderSoDuplicatesDoNotMultiplyTheDiff() {
    let old = MarkdownRow.parse("- [0] AXButton \"OK\"\n- [1] AXButton \"OK\"\n- [2] AXButton \"OK\"")
    let new = MarkdownRow.parse("- [0] AXButton \"OK\"\n- [1] AXButton \"OK\"")
    let report = TreeDiff.compare(old: old, new: new)
    #expect(report.removed.count == 1 && report.added.isEmpty && report.changed.isEmpty)
}

@Test func theModelSideParserReadsWhatTheDiffRenders() {
    let report = TreeDiff.compare(old: MarkdownRow.parse(before), new: MarkdownRow.parse(after))
    let parsed = RowDiff(text: report.render(since: "s00000001", snapshot: "s00000002", focus: nil), snapshot: "s00000002")
    #expect(parsed.added.map(\.token) == ["s00000002:2"] && parsed.added.first?.label == "Pin")
    #expect(parsed.changed.map(\.token) == ["s00000002:1"] && parsed.changed.first?.value == "ab")
    #expect(parsed.reindexed && parsed.removed.isEmpty)
}

@Test func aDiffThatIsMostOfTheTreeIsNotWorthReading() {
    let report = TreeDiff.compare(old: MarkdownRow.parse(before), new: MarkdownRow.parse(after))
    #expect(!report.isTooLarge(comparedWith: 10_000))
    #expect(report.isTooLarge(comparedWith: report.renderedLength))
    #expect(!TreeDiff.compare(old: [], new: []).isTooLarge(comparedWith: 0), "no change is never too large")
}

@Test func aDiffOfAHugeTreeStaysLinear() {
    let old = (0..<20_000).map { "- [\($0)] AXTextField \"f\($0)\" = \"v\"" }.joined(separator: "\n")
    let new = old.replacingOccurrences(of: "\"f19999\" = \"v\"", with: "\"f19999\" = \"w\"")
    let report = TreeDiff.compare(old: MarkdownRow.parse(old), new: MarkdownRow.parse(new))
    #expect(report.changed.count == 1 && report.added.isEmpty && report.removed.isEmpty)
}

// MARK: Hooks

@Test func anUnimplementedRouteRefusesInTheHelpersShape() async throws {
    let driver = RickComputerDriver(ax: FakeComputerAX())
    for name in ["press_key", "hotkey", "scroll", "drag", "move_cursor"] {
        let reply = try await driver.call(name, ["pid": .number(5), "session": .string("a")])
        let report = ActionReport(reply)
        #expect(report.outcome == .refused && report.code == "background_unavailable", "\(name)")
    }
    for name in ["get_browser_state", "browser_prepare", "browser_click", "browser_navigate", "page"] {
        let reply = try await driver.call(name, [:])
        #expect(reply["isError"] == .bool(true) && CUADesktopDriver.refusalCode(reply) == "browser_unavailable", "\(name)")
    }
}

private struct RecordingInput: RickComputerInput {
    let seen: @Sendable (ComputerInputRequest) -> Void
    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue {
        seen(request)
        return ComputerReply.action("pressed", effect: "unverifiable", route: "synthetic_events")
    }
}

@Test func aRegisteredHookGetsTheResolvedTargetAndOtherRoutesStayRefused() async throws {
    let box = LockedBox<ComputerInputRequest?>(nil)
    let driver = RickComputerDriver(ax: FakeComputerAX(), input: RecordingInput { request in box.set(request) })
    let reply = try await driver.call("press_key", ["pid": .number(5), "window_id": .number(9), "key": .string("return"), "session": .string("a")])
    #expect(ActionReport(reply).outcome == .sent)
    let request = try #require(box.value)
    #expect(request.tool == "press_key" && request.arguments.string("key") == "return" && request.target?.pid == 5 && request.target?.windowID == 9)
    #expect(ActionReport(try await driver.call("scroll", ["pid": .number(5)])).code == "background_unavailable")
}

@Test func aStaleTokenNeverReachesAHook() async throws {
    let box = LockedBox<ComputerInputRequest?>(nil)
    let driver = RickComputerDriver(ax: FakeComputerAX(), input: RecordingInput { request in box.set(request) })
    let reply = try await driver.call("press_key", ["element_token": .string("s00000001:0"), "key": .string("a")])
    #expect(ActionReport(reply).isStale && box.value == nil)
    let capture = try await driver.call("press_key", ["pid": .number(5), "capture_id": .string("nope")])
    #expect(ActionReport(capture).code == "px_capture_unavailable" && box.value == nil)
}

@Test func onlyTheHelpersToolNamesAreServed() async throws {
    let driver = RickComputerDriver(ax: FakeComputerAX())
    await #expect(throws: SoftFailure.self) { _ = try await driver.call("get_cursor_position", [:]) }
    #expect(RickComputerDriver.allowed == Set(["health_report", "check_permissions", "list_windows", "get_window_state", "launch_app", "click", "type_text", "set_value", "press_key",
         "hotkey", "invoke_menu", "scroll", "drag", "move_cursor", "verify_state", "end_session", "page", "get_browser_state", "browser_prepare",
         "browser_click", "browser_navigate"]))
    let ended = try await driver.call("end_session", ["session": .string("a")])
    #expect(ended["structuredContent"]?["active"] == .bool(false))
    await driver.close()
    await #expect(throws: SoftFailure.self) { _ = try await driver.call("end_session", [:]) }
}

final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
}

@Test func driverReplyThatRefusesOrReportsForegroundDeliveryIsNotSuccess() {
    #expect(throws: SoftFailure.self) {
        try CUADesktopDriver.requireSuccess(.object(["structuredContent": .object(["delivery": .object(["mode": .string("foreground")])])]))
    }
    #expect(throws: SoftFailure.self) {
        try CUADesktopDriver.requireSuccess(.object(["isError": .bool(true)]))
    }
}

@Test func nothingPostsToTheGlobalHIDTap() throws {
    let sources = Bundle.module.resourceURL!.appendingPathComponent("Sources")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var posting: [String] = []
    var scanned = 0
    for case let file as URL in files where file.pathExtension == "swift" {
        scanned += 1
        if try String(contentsOf: file, encoding: .utf8).contains(".cghidEventTap") { posting.append(file.lastPathComponent) }
    }
    #expect(scanned > 100, "the scan found only \(scanned) source files")
    #expect(posting == ["RealPointer.swift"], "only the real-pointer host posts to the HID tap")
}
