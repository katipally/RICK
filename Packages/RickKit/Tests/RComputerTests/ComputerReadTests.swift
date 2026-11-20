import ApplicationServices
import CoreGraphics
import Foundation
import Testing
import os
@testable import RChat
@testable import RComputer

private let appPID: pid_t = 4242
private let windowID = 7

private func buttons(_ count: Int) -> [FakeComputerElement] {
    (0..<count).map { FakeComputerElement("AXButton", "b\($0)", actions: ["AXPress"], frame: CGRect(x: 0, y: CGFloat($0) * 10, width: 40, height: 10)) }
}

private func window(_ children: [FakeComputerElement]) -> FakeComputerElement { FakeComputerElement("AXWindow", "Main", window: windowID, children) }

private func makeDriver(_ children: [FakeComputerElement], input: any RickComputerInput = UnavailableComputerInput()) -> RickComputerDriver {
    let app = FakeComputerElement("AXApplication", "", [window(children)])
    var host = ComputerHost()
    host.windows = { [WindowRecord(windowID: windowID, pid: appPID, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 400, height: 300), layer: 0, zIndex: 1, isOnScreen: true)] }
    return RickComputerDriver(ax: FakeComputerAX(apps: [appPID: app]), input: input, host: host)
}

private func read(_ driver: RickComputerDriver, _ extra: [String: JSONValue] = [:]) async throws -> JSONValue {
    var args: [String: JSONValue] = ["pid": .number(Double(appPID)), "window_id": .number(Double(windowID)), "session": .string("s"), "include_screenshot": .bool(false)]
    args.merge(extra) { _, new in new }
    return try await driver.call("get_window_state", args)
}

@Test func theWalkNumbersControlsInOrderAndStopsAtTheNodeBudget() {
    let app = FakeComputerElement("AXApplication", "", [window(buttons(40))])
    var options = TreeOptions()
    options.maxElements = 6
    let walk = TreeWalker.walk(application: app, window: windowID, options: options)
    #expect(walk.stop == .nodeBudget && walk.visited == 6)
    #expect(walk.addressable.map(\.index) == [0, 1, 2, 3, 4])
    #expect(walk.pending > 0 && walk.note?.contains("PARTIAL TREE") == true)
}

@Test func aNodeThatRanPastTheWallLimitIsGivenBackAndStopsTheWalk() {
    let ticks = OSAllocatedUnfairLock(initialState: 0)
    let base = ContinuousClock.now
    var budget = TreeBudget(maxElements: 10, timeoutMillis: 100, now: { ticks.withLock { $0 += 1; return base + .milliseconds(60 * $0) } })
    #expect(budget.admit() && budget.visited == 1)
    #expect(budget.overran() && budget.stop == .timeout && budget.visited == 0 && budget.pending == 1, "the read of the admitted node took the clock past the limit")
    #expect(budget.admit() == false)
}

@Test func theWalkReadsEveryControlOfASmallWindow() {
    let app = FakeComputerElement("AXApplication", "", [window(buttons(12))])
    let walk = TreeWalker.walk(application: app, window: windowID, options: TreeOptions())
    #expect(walk.stop == nil && walk.addressable.count == 12 && walk.scope == .matched)
}

@Test func aSheetListedOnlyUnderAXSheetsIsWalkedAndOneAmongTheChildrenIsWalkedOnce() {
    let field = FakeComputerElement("AXTextField", "Name", actions: ["AXConfirm"], frame: CGRect(x: 10, y: 10, width: 100, height: 20))
    let hidden = FakeComputerElement("AXSheet", "Save", [field])
    let shown = FakeComputerElement("AXSheet", "Open", [FakeComputerElement("AXButton", "Go", actions: ["AXPress"])])
    let main = window(buttons(1) + [shown])
    main.setList("AXSheets", [hidden, shown])
    let walk = TreeWalker.walk(application: FakeComputerElement("AXApplication", "", [main]), window: windowID, options: TreeOptions())
    #expect(walk.addressable.map(\.title) == ["b0", "Go", "Name"], "\(walk.addressable.map(\.title))")
    let sheetRows = Dictionary(uniqueKeysWithValues: walk.addressable.map { ($0.title, $0.inSheet) })
    #expect(sheetRows == ["b0": false, "Go": true, "Name": true], "\(sheetRows)")
    let listed = walk.addressable.map { RickComputerDriver.entry($0, snapshot: 1, pixelFrame: nil) }
    #expect(listed.map { $0["in_sheet"] == .bool(true) } == [false, true, true] && SnapshotRow(listed[1])?.inSheet == true && SnapshotRow(listed[0])?.inSheet == false)
}

@Test func aWindowTheAppDoesNotClaimIsNotAWalkedTree() {
    let app = FakeComputerElement("AXApplication", "", [window(buttons(3))])
    let walk = TreeWalker.walk(application: app, window: 999, options: TreeOptions(), owner: { .unknown })
    #expect(walk.scope == .notFound && walk.nodes.isEmpty)
}

private struct ClickRecorder: RickComputerInput {
    let tokens: LockedBox<[String]>
    func click(_ request: ComputerInputRequest) async throws -> JSONValue {
        tokens.set(tokens.value + [request.target?.resolved?.token ?? ""])
        return ComputerReply.action("sent", effect: "unverifiable", route: "cgevent")
    }
}

@Test func aReadPublishesTokensAndAClickThroughOneReachesTheInputWithItsRow() async throws {
    let items = buttons(3)
    let tokens = LockedBox<[String]>([])
    let driver = makeDriver(items, input: ClickRecorder(tokens: tokens))
    let state = try await read(driver)
    let snapshot = try #require(state["structuredContent"]?["snapshot_id"]?.string)
    #expect(state["structuredContent"]?["element_count"]?.integer == 3)
    let reply = try await driver.call("click", ["element_token": .string("\(snapshot):1"), "session": .string("s")])
    #expect(ActionReport(reply).outcome == .sent)
    #expect(tokens.value == ["\(snapshot):1"] && items.allSatisfy { $0.performed.isEmpty })
}

@Test func readingAWindowAgainRetiresTheEarlierTokens() async throws {
    let driver = makeDriver(buttons(2))
    let first = try #require(try await read(driver)["structuredContent"]?["snapshot_id"]?.string)
    let second = try await read(driver)
    #expect(second["structuredContent"]?["invalidated_snapshot_ids"]?.array?.first?.string == first)
    let stale = try await driver.call("click", ["element_token": .string("\(first):0"), "session": .string("s")])
    #expect(ActionReport(stale).code == "stale_element")
}

@Test func endingASessionDropsItsTokens() async throws {
    let driver = makeDriver(buttons(2))
    let token = try #require(try await read(driver)["structuredContent"]?["snapshot_id"]?.string) + ":0"
    _ = try await driver.call("end_session", ["session": .string("s")])
    let gone = try await driver.call("click", ["element_token": .string(token), "session": .string("s")])
    #expect(["stale_element", "invalid_element_token"].contains(ActionReport(gone).code ?? ""))
}

@Test func aLaterReadOfTheSameViewIsAnsweredAsADiff() async throws {
    let items = buttons(3)
    let driver = makeDriver(items)
    _ = try await read(driver)
    items[2].edit { $0.title = "renamed" }
    let diff = try await read(driver, ["since": .string("latest")])
    let data = try #require(diff["structuredContent"])
    #expect(data["since_status"]?.string == "diff" && data["tree_diff"]?.string?.contains("renamed") == true)
    #expect(data["tree_markdown"] == nil)
}

@Test func aDiffWithNoEarlierReadFallsBackToAFullReadAndSaysWhy() async throws {
    let driver = makeDriver(buttons(2))
    let data = try #require(try await read(driver, ["since": .string("latest")])["structuredContent"])
    #expect(data["since_status"]?.string == "no_baseline" && data["tree_markdown"]?.string?.contains("b1") == true)
}

@Test func aQueryNarrowsTheMarkdownAndKeepsTheFullWalkAddressable() async throws {
    let driver = makeDriver(buttons(30))
    let data = try #require(try await read(driver, ["query": .string("b17")])["structuredContent"])
    let markdown = try #require(data["tree_markdown"]?.string)
    #expect(markdown.contains("b17") && !markdown.contains("b3\""))
}

@Test func theNodeBudgetIsTheCallersMaxElements() async throws {
    let driver = makeDriver(buttons(40))
    let data = try #require(try await read(driver, ["max_elements": .number(8)])["structuredContent"])
    #expect(data["truncated"] == .bool(true) && data["truncation_reason"]?.string == "node_budget")
    #expect((data["element_count"]?.integer ?? 99) <= 8)
}

@Test func aWindowThatIsGoneIsRefusedWithAWayForward() async throws {
    let driver = makeDriver(buttons(1))
    let reply = try await read(driver, ["window_id": .number(555)])
    let report = ActionReport(reply)
    #expect(report.outcome == .refused && report.code == "window_id_not_found" && report.next == "windows" && report.nextStep == "windows")
}

private func driver(capturing shots: @escaping @Sendable (Int) -> WindowShot, count: OSAllocatedUnfairLock<Int>) -> RickComputerDriver {
    var host = ComputerHost()
    host.windows = { [WindowRecord(windowID: windowID, pid: appPID, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 400, height: 300), layer: 0, zIndex: 1, isOnScreen: true)] }
    host.capture = { _, _ in shots(count.withLock { $0 += 1; return $0 }) }
    return RickComputerDriver(ax: FakeComputerAX(apps: [:]), host: host)
}

private func shot(frame: CGRect) -> WindowShot { WindowShot(png: Data([1]), pixelSize: CGSize(width: 800, height: 600), frame: frame) }
private let screenshotOnly: [String: JSONValue] = ["include_screenshot": .bool(true), "include_accessibility_tree": .bool(false)]

@Test func aCaptureSizedFromAFrameTheWindowNoLongerHasIsTakenAgain() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let resized = driver(capturing: { call in shot(frame: call == 1 ? CGRect(x: 0, y: 0, width: 400, height: 200) : CGRect(x: 0, y: 0, width: 400, height: 300)) }, count: calls)
    let reply = try await read(resized, screenshotOnly)
    #expect(calls.withLock { $0 } == 2, "the shot sized from a 400x200 frame was thrown away and the window shot again")
    #expect(reply["structuredContent"]?["screenshot_frame_valid"] == .bool(true) && reply["structuredContent"]?["screenshot_scale"] == .number(2))
}

@Test func aWindowThatKeepsChangingSizeGivesNoScreenshotToAimFrom() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let moving = driver(capturing: { call in shot(frame: CGRect(x: 0, y: 0, width: 400, height: CGFloat(100 + call))) }, count: calls)
    let reply = try await read(moving, screenshotOnly)
    #expect(calls.withLock { $0 } == 2)
    #expect(reply["structuredContent"]?["screenshot_frame_valid"] == .bool(false) && reply["structuredContent"]?["capture_id"] == nil)
    #expect(reply["structuredContent"]?["screenshot_error"]?["message"]?.string?.contains("resized") == true)
}

@Test func aFrameWithinAPointOfTheWindowIsTheSameWindow() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let steady = driver(capturing: { _ in shot(frame: CGRect(x: 0, y: 0, width: 400.6, height: 299.5)) }, count: calls)
    #expect(try await read(steady, screenshotOnly)["structuredContent"]?["screenshot_frame_valid"] == .bool(true))
    #expect(calls.withLock { $0 } == 1)
}

@Test func aShotJustTakenHereIsReadBackWithoutDecodingItsPNG() {
    let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let image = context.makeImage()!
    LocalShots.put("c-local", image)
    let reply = JSONValue.object(["structuredContent": .object(["snapshot_id": .string("s1"), "capture_id": .string("c-local")]),
                                  "content": .array([.object(["type": .string("image"), "data": .string("not a png")])])])
    #expect(WindowRead(reply)?.image === image, "taken from the process's own copy, so the undecodable bytes were never looked at")
    #expect(WindowRead(reply)?.image == nil, "and only once")
}

@Test func theCapturedImageIsKeptForOnlyTheNewestFewShots() {
    let image = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    for id in 0...LocalShots.capacity { LocalShots.put("kept-\(id)", image) }
    #expect(LocalShots.take("kept-0") == nil && LocalShots.take("kept-\(LocalShots.capacity)") != nil)
}

@Test func aRawScreenCaptureKitErrorIsToldAsTheReadableLine() {
    struct Raw: Error {}
    #expect(WindowCapture.softened(CancellationError()) is CancellationError)
    #expect(WindowCapture.softened(SoftFailure("kept")) is SoftFailure)
    #expect((WindowCapture.softened(Raw()) as? SoftFailure)?.message.contains("could not be captured") == true || (WindowCapture.softened(Raw()) as? SoftFailure)?.message == ComputerPermissions.screenRecordingMessage)
}

@Test func listWindowsHidesOwnWindowsAndNonTopLevelLayersUnlessAPidIsNamed() async throws {
    let own = ProcessInfo.processInfo.processIdentifier
    let records = [WindowRecord(windowID: 1, pid: appPID, appName: "Fake", title: "A", bounds: .zero, layer: 0, zIndex: 3, isOnScreen: true),
                   WindowRecord(windowID: 2, pid: appPID, appName: "Fake", title: "menu", bounds: .zero, layer: 25, zIndex: 2, isOnScreen: true),
                   WindowRecord(windowID: 3, pid: own, appName: "Rick", title: "me", bounds: .zero, layer: 0, zIndex: 1, isOnScreen: true)]
    var host = ComputerHost()
    host.windows = { records }
    let driver = RickComputerDriver(ax: FakeComputerAX(trusted: false), host: host)
    func ids(_ reply: JSONValue) -> [Int] { (reply["structuredContent"]?["windows"]?.array ?? []).compactMap { $0["window_id"]?.integer } }
    #expect(ids(try await driver.call("list_windows", [:])) == [1])
    #expect(ids(try await driver.call("list_windows", ["pid": .number(Double(appPID))])) == [1, 2])
}

@Test func aWindowlessAppListsNoHelperWindowsAndAMinimizedWindowSaysSo() async throws {
    let helper = WindowRecord(windowID: 1, pid: appPID, appName: "Fake", title: "", bounds: CGRect(x: 0, y: 0, width: 100, height: 100), layer: 0, zIndex: 2, isOnScreen: false)
    let minimized = WindowRecord(windowID: 2, pid: appPID, appName: "Fake", title: "Doc", bounds: CGRect(x: 0, y: 0, width: 400, height: 300), layer: 0, zIndex: 1, isOnScreen: false)
    func listed(_ records: [WindowRecord], _ app: FakeComputerElement) async throws -> [JSONValue] {
        var host = ComputerHost()
        host.windows = { records }
        let driver = RickComputerDriver(ax: FakeComputerAX(apps: [appPID: app]), host: host)
        return try await driver.call("list_windows", ["pid": .number(Double(appPID))])["structuredContent"]?["windows"]?.array ?? []
    }
    #expect(try await listed([helper], FakeComputerElement("AXApplication")).isEmpty, "the app lists no window, so an untitled off-screen one is a helper")
    let doc = FakeComputerElement("AXWindow", "Doc", window: 2)
    doc.setAttribute(kAXMinimizedAttribute, "1")
    let app = FakeComputerElement("AXApplication")
    app.setList(kAXWindowsAttribute, [doc])
    let kept = try await listed([helper, minimized], app)
    #expect(kept.map { $0["window_id"]?.integer } == [2] && kept[0]["minimized"] == .bool(true))
}

@Test func aListOfOneAppSaysEachWindowsSubroleAndWhetherItIsMainAndFocusedButAnAllAppsListDoesNot() async throws {
    let orb = WindowRecord(windowID: 1, pid: appPID, appName: "Fake", title: "Siri Waveform Orb", bounds: CGRect(x: 0, y: 0, width: 280, height: 168), layer: 0, zIndex: 3, isOnScreen: true)
    let doc = WindowRecord(windowID: 2, pid: appPID, appName: "Fake", title: "Untitled", bounds: CGRect(x: 0, y: 0, width: 800, height: 600), layer: 0, zIndex: 1, isOnScreen: true)
    let orbElement = FakeComputerElement("AXWindow", "Siri Waveform Orb", window: 1), docElement = FakeComputerElement("AXWindow", "Untitled", window: 2)
    orbElement.setAttribute(kAXSubroleAttribute, "AXSystemDialog")
    docElement.setAttribute(kAXSubroleAttribute, "AXStandardWindow"); docElement.setAttribute(kAXMainAttribute, "1"); docElement.setAttribute(kAXFocusedAttribute, "1")
    let app = FakeComputerElement("AXApplication")
    app.setList(kAXWindowsAttribute, [orbElement, docElement])
    var host = ComputerHost()
    host.windows = { [orb, doc] }
    let driver = RickComputerDriver(ax: FakeComputerAX(apps: [appPID: app]), host: host)
    let one = try await driver.call("list_windows", ["pid": .number(Double(appPID))])["structuredContent"]?["windows"]?.array ?? []
    #expect(one.map { $0["subrole"]?.string } == ["AXSystemDialog", "AXStandardWindow"] && one.map { $0["is_main"] } == [.bool(false), .bool(true)] && one.map { $0["is_focused"] } == [.bool(false), .bool(true)])
    let all = try await driver.call("list_windows", [:])["structuredContent"]?["windows"]?.array ?? []
    #expect(all.count == 2 && all.allSatisfy { $0["subrole"]?.string == "" && $0["is_main"] == .bool(false) }, "reading three attributes of every window of every app is not worth it")
}

@Test func theMenuBarOfAnAppWithNoWindowIsReadAsWindowZero() async throws {
    let file = FakeComputerElement("AXMenuBarItem", "File", actions: ["AXPress"])
    let app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXMenuBar", "", [file])])
    var host = ComputerHost()
    host.windows = { [] }
    let driver = RickComputerDriver(ax: FakeComputerAX(apps: [appPID: app]), host: host)
    let reply = try await read(driver, ["window_id": .number(0), "tree_format": .string("elements")])
    let rows = try #require(reply["structuredContent"]?["elements"]?.array)
    #expect(reply["isError"] != .bool(true) && rows.contains { $0["label"]?.string == "File" && $0["element_token"] != nil } && reply["structuredContent"]?["window_id"]?.integer == 0, "\(reply)")
    let missing = try await read(driver, ["window_id": .number(9)])
    #expect(ActionReport(missing).code == "window_id_not_found", "a window id that is not 0 is still checked")
}

// MARK: Text style

private func styled(_ runs: [FontRun], selection: NSRange = NSRange(location: 0, length: 0), role: String = "AXTextArea", subrole: String = "") -> FakeComputerElement {
    let area = FakeComputerElement(role, "Body", value: "Rick test line", subrole: subrole)
    area.setSettable([kAXValueAttribute])
    area.setText(selection: selection, fonts: runs)
    return area
}

private let regular = FontRun(font: "Helvetica", size: 12, length: 14)
private let heavy = FontRun(font: "Helvetica-Bold", size: 12, length: 14)

@Test func aFontNameCarriesItsWeightAndSlant() {
    #expect(!regular.bold && !regular.italic)
    #expect(heavy.bold && !heavy.italic)
    #expect(FontRun(font: "Helvetica-BoldOblique", size: 12, length: 1).italic)
    #expect(FontRun(font: ".AppleSystemUIFontHeavy", size: 12, length: 1).bold)
    #expect(FontRun(font: "TimesNewRomanPS-ItalicMT", size: 12, length: 1).italic)
}

@Test func theStyleOfASelectionOrOfTheWholeTextSaysWhichItIsAndWhetherItIsUniform() throws {
    let caret = try #require(styled([regular], selection: NSRange(location: 14, length: 0)).textStyle())
    #expect(caret.bold == false && caret.italic == false && !caret.isSelection)
    #expect(caret.summary == "text 14 chars, caret 14: regular, Helvetica 12pt")
    let selected = try #require(styled([heavy], selection: NSRange(location: 0, length: 14)).textStyle())
    #expect(selected.bold == true && selected.summary == "selection chars 0-14: bold, Helvetica-Bold 12pt")
    let mixed = try #require(styled([regular, heavy]).textStyle())
    #expect(mixed.bold == nil && mixed.summary.contains("mixed, Helvetica 12pt | Helvetica-Bold 12pt"))
}

@Test func anEmptyTextOrOneWithoutFontsHasNoStyle() {
    #expect(styled([]).textStyle() == nil)
    let empty = FakeComputerElement("AXTextArea", "Body")
    empty.setText(selection: NSRange(location: 0, length: 0), fonts: [])
    #expect(empty.textStyle() == nil)
    #expect(FakeComputerElement("AXTextArea", "Body", value: "x").textStyle() == nil, "an element that reports no selection")
}

@Test func aTextAreaRowCarriesItsFormatAndAWebOrSecureFieldDoesNot() {
    let area = styled([heavy], selection: NSRange(location: 0, length: 14))
    let secret = styled([regular], role: "AXTextField", subrole: kAXSecureTextFieldSubrole)
    let web = FakeComputerElement("AXWebArea", "Page", [styled([regular])])
    let walk = TreeWalker.walk(application: FakeComputerElement("AXApplication", "", [window([area, secret, web])]), window: windowID, options: TreeOptions())
    let areaRow = walk.markdown.split(separator: "\n").first { $0.contains("AXTextArea") && $0.contains("format=") }
    #expect(areaRow?.contains("format=\"selection chars 0-14: bold, Helvetica-Bold 12pt\"") == true, "\(walk.markdown)")
    #expect(walk.markdown.components(separatedBy: "format=").count == 2, "only the native text area")
}

@Test func aChangedSelectionOrFontIsAChangeOfTheRowsTheDiffSees() {
    let area = styled([regular], selection: NSRange(location: 14, length: 0))
    func rows() -> [MarkdownRow] {
        MarkdownRow.parse(TreeWalker.walk(application: FakeComputerElement("AXApplication", "", [window([area])]), window: windowID, options: TreeOptions()).markdown)
    }
    let before = rows()
    #expect(TreeDiff.compare(old: before, new: rows()).isEmpty)
    area.setText(selection: NSRange(location: 0, length: 14), fonts: [regular])
    let selected = TreeDiff.compare(old: before, new: rows())
    #expect(selected.changed.count == 1 && selected.changed[0].text.contains("selection chars 0-14"))
    area.setText(selection: NSRange(location: 0, length: 14), fonts: [heavy])
    #expect(TreeDiff.compare(old: rows(), new: before).changed.count == 1)
}

@Test func theElementsReadCarriesTheFormatAndWhetherItIsUniformlyBold() async throws {
    let area = styled([heavy], selection: NSRange(location: 0, length: 14))
    let reply = try await read(makeDriver([area]), ["tree_format": .string("elements")])
    let entry = try #require(reply["structuredContent"]?["elements"]?.array?.first { $0["role"]?.string == "AXTextArea" })
    #expect(entry["format"]?.string == "selection chars 0-14: bold, Helvetica-Bold 12pt" && entry["bold"] == .bool(true) && entry["italic"] == .bool(false))
    let mixed = try await read(makeDriver([styled([regular, heavy])]), ["tree_format": .string("elements")])
    let row = try #require(mixed["structuredContent"]?["elements"]?.array?.first { $0["role"]?.string == "AXTextArea" })
    #expect(row["format"]?.string?.contains("mixed") == true && row["bold"] == nil)
    #expect(SnapshotRow(entry)?.line.hasSuffix("| selection chars 0-14: bold, Helvetica-Bold 12pt") == true)
}

@Test func anElementWithANonFiniteFrameIsListedWithoutAFrameInsteadOfCrashingTheRead() {
    let broken = FakeComputerElement("AXButton", "Broken", actions: ["AXPress"], frame: CGRect(x: CGFloat.nan, y: 0, width: .infinity, height: 10))
    let fine = FakeComputerElement("AXButton", "Fine", actions: ["AXPress"], frame: CGRect(x: 10, y: 20, width: 40, height: 10))
    let walk = TreeWalker.walk(application: FakeComputerElement("AXApplication", "", [window([broken, fine])]), window: windowID, options: TreeOptions())
    let pixelFrame = ScreenshotFrame(origin: .zero, scale: 2)
    let entries = walk.addressable.map { RickComputerDriver.entry($0, snapshot: 1, pixelFrame: pixelFrame) }
    #expect(entries.count == 2)
    #expect(entries[0]["frame"] == nil && entries[0]["screenshot_frame"] == nil)
    #expect(entries[1]["screenshot_frame"]?["x"] == .int(20) && entries[1]["screenshot_frame"]?["w"] == .int(80))
    #expect(RickComputerDriver.entry(walk.addressable[1], snapshot: 1, pixelFrame: ScreenshotFrame(origin: .zero, scale: .nan))["screenshot_frame"] == nil)
}

@Test func aWindowFrameThatIsNotFiniteIsDescribedWithoutTrapping() {
    #expect(WindowFrames.describe(CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)) == "unknown")
    #expect(WindowFrames.describe(CGRect(x: 1, y: 2, width: 30, height: 40)) == "1,2 30x40")
}

@Test func aUrlWithASchemeIsAUrlAndAnythingElseIsAPath() {
    let pane = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    #expect(AppLauncher.url(pane)?.scheme == "x-apple.systempreferences" && AppLauncher.url(pane)?.isFileURL == false)
    #expect(AppLauncher.url("https://example.com/a")?.scheme == "https" && AppLauncher.url("mailto:a@b.co")?.scheme == "mailto")
    #expect(AppLauncher.url("/Users/me/a b.txt")?.isFileURL == true && AppLauncher.url("notes.txt")?.isFileURL == true)
    #expect(AppLauncher.url("http://") == nil)
}

@Test func launchWithOnlyUrlsAndNoInstalledAppOpensThemWithTheirHandler() async throws {
    let opened = OSAllocatedUnfairLock(initialState: [URL]())
    var host = ComputerHost()
    host.windows = { [] }
    host.openURL = { url in opened.withLock { $0.append(url) }; return LaunchedApp(pid: appPID, bundleID: "com.apple.systempreferences", name: "System Settings") }
    let driver = RickComputerDriver(ax: FakeComputerAX(apps: [:]), host: host)
    let pane = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    let reply = try await driver.call("launch_app", ["name": .string("No Such App 9z3q"), "urls": .array([.string(pane)])])
    #expect(opened.withLock { $0.map(\.absoluteString) } == [pane])
    #expect(reply["structuredContent"]?["bundle_id"] == .string("com.apple.systempreferences"), "\(reply)")
    let missing = try await driver.call("launch_app", ["name": .string("No Such App 9z3q")])
    #expect(missing["structuredContent"]?["error_code"] == .string("app_not_found") || missing["content"]?.array?.first?["text"]?.string?.contains("not installed") == true, "\(missing)")
    #expect(opened.withLock { $0.count } == 1)
}
