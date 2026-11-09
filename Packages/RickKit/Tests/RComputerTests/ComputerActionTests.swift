import ApplicationServices
import CoreGraphics
import Foundation
import os
import Testing
@testable import RChat
@testable import RComputer

private let pid: pid_t = 77

private struct Recorder: RickComputerInput {
    let seen: LockedBox<[String]>
    let requests: LockedBox<[[String: JSONValue]]>
    func click(_ request: ComputerInputRequest) async throws -> JSONValue { record(request) }
    func typeText(_ request: ComputerInputRequest) async throws -> JSONValue { record(request) }
    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue { record(request) }
    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue { record(request) }
    private func record(_ request: ComputerInputRequest) -> JSONValue {
        seen.set(seen.value + [request.tool])
        requests.set(requests.value + [request.arguments.values])
        return ComputerReply.action("sent", effect: "unverifiable", route: "synthetic_events")
    }
}

private struct Rig {
    let driver: RickComputerDriver
    let seen = LockedBox<[String]>([])
    let requests = LockedBox<[[String: JSONValue]]>([])
    let app: FakeComputerElement

    init(_ children: [FakeComputerElement], menuBar: FakeComputerElement? = nil) {
        app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: 3, children)])
        if let menuBar { app.setRelated(kAXMenuBarAttribute, menuBar) }
        var host = ComputerHost()
        host.windows = { [WindowRecord(windowID: 3, pid: pid, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 200, height: 100), layer: 0, zIndex: 1, isOnScreen: true)] }
        driver = RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: Recorder(seen: seen, requests: requests), host: host)
    }

    func read() async throws -> String {
        let reply = try await driver.call("get_window_state", ["pid": .number(Double(pid)), "window_id": .number(3), "session": .string("a"), "include_screenshot": .bool(false)])
        return try #require(reply["structuredContent"]?["snapshot_id"]?.string)
    }

    func call(_ tool: String, row: Int?, _ extra: [String: JSONValue] = [:]) async throws -> JSONValue {
        var args: [String: JSONValue] = ["pid": .number(Double(pid)), "session": .string("a")]
        if let row {
            let snapshot = try await read()
            args["element_token"] = .string("\(snapshot):\(row)")
        }
        return try await driver.call(tool, args.merging(extra) { _, new in new })
    }
}

// MARK: click

@Test func clickPressesTheElementThroughAccessibilityAndNeverSendsEvents() async throws {
    let save = FakeComputerElement("AXButton", "Save", actions: ["AXPress"])
    let rig = Rig([save])
    let reply = try await rig.call("click", row: 0)
    let report = ActionReport(reply)
    #expect(report.outcome == .sent && report.route == "accessibility" && report.delivery == "background")
    #expect(save.performed == ["AXPress"] && rig.seen.value.isEmpty)
}

@Test func aCheckboxThatFlipsConfirmsItsOwnClick() async throws {
    let box = FakeComputerElement("AXCheckBox", "Agree", actions: ["AXPress"])
    box.onPerform { _ in box.setControl(ControlState(value: "1")) }
    let reply = try await Rig([box]).call("click", row: 0)
    #expect(ActionReport(reply).effect == "confirmed")
}

@Test func aRowWithNoPressActionIsChosenByItsSelectedAttribute() async throws {
    let row = FakeComputerElement("AXRow", "Item", actions: ["AXShowMenu"])
    row.setSettable([kAXSelectedAttribute])
    row.setAttribute(kAXSelectedAttribute, "0")
    let rig = Rig([row])
    _ = try await rig.call("click", row: 0)
    #expect(row.writes[kAXSelectedAttribute] == "1" && row.performed.isEmpty)
}

@Test func anElementNothingCanPressGoesToThePointerRoute() async throws {
    let rig = Rig([FakeComputerElement("AXImage", "Logo", actions: ["AXShowMenu"])])
    _ = try await rig.call("click", row: 0)
    #expect(rig.seen.value == ["click"])
}

@Test func aClickWithoutATokenGoesToThePointerRoute() async throws {
    let rig = Rig([])
    _ = try await rig.driver.call("click", ["pid": .number(Double(pid)), "x": .number(5), "y": .number(5), "session": .string("a")])
    #expect(rig.seen.value == ["click"])
}

@Test func aDisabledElementIsRefusedBeforeAnythingIsSent() async throws {
    let off = FakeComputerElement("AXButton", "Off", actions: ["AXPress"])
    let rig = Rig([off])
    let token = "\(try await rig.read()):0"
    off.edit { $0.enabled = false }
    let reply = try await rig.driver.call("click", ["element_token": .string(token), "session": .string("a")])
    #expect(ActionReport(reply).outcome == .refused && ActionReport(reply).code == "element_disabled")
    #expect(off.performed.isEmpty)
}

@Test func anAppThatStopsAnsweringIsARefusalNotAGuess() async throws {
    let save = FakeComputerElement("AXButton", "Save", actions: ["AXPress"])
    save.setPerformResult(.unreachable)
    let report = ActionReport(try await Rig([save]).call("click", row: 0))
    #expect(report.outcome == .refused && report.code == "ax_unreachable")
}

@Test func aClickThatAsksForTheForegroundGoesToThePointerRouteAndNeverPressesTheElement() async throws {
    let save = FakeComputerElement("AXButton", "Save", actions: ["AXPress"])
    let rig = Rig([save])
    _ = try await rig.call("click", row: 0, ["delivery_mode": .string("foreground")])
    #expect(save.performed.isEmpty && rig.seen.value == ["click"])
}

@Test func typingThatAsksForTheForegroundSkipsTheAccessibilityWrite() async throws {
    let field = FakeComputerElement("AXTextField", "Name", value: "a", actions: ["AXConfirm"])
    field.setSettable([kAXSelectedTextAttribute])
    field.setInsertsText(true)
    let rig = Rig([field])
    let reply = try await rig.call("type_text", row: 0, ["text": .string("Rick"), "delivery_mode": .string("foreground")])
    #expect(field.writes.isEmpty && rig.seen.value == ["type_text"], "\(reply)")
}

// MARK: set_value

@Test func setValueWritesTextAndReadsItBack() async throws {
    let field = FakeComputerElement("AXTextField", "Name", actions: ["AXConfirm"])
    field.setSettable([kAXValueAttribute])
    let reply = try await Rig([field]).call("set_value", row: 0, ["value": .string("Rick")])
    #expect(field.writes[kAXValueAttribute] == "Rick")
    #expect(ActionReport(reply).effect == "confirmed")
}

@Test func setValueTakesNumbersForSlidersAndFlagsForCheckboxes() async throws {
    let slider = FakeComputerElement("AXSlider", "Volume", actions: ["AXIncrement"])
    let box = FakeComputerElement("AXCheckBox", "On", actions: ["AXPress"])
    for element in [slider, box] { element.setSettable([kAXValueAttribute]) }
    let rig = Rig([slider, box])
    _ = try await rig.call("set_value", row: 0, ["value": .string("8")])
    _ = try await rig.call("set_value", row: 1, ["value": .string("on")])
    #expect(slider.writes[kAXValueAttribute] == "8" && box.writes[kAXValueAttribute] == "1")
    let bad = ActionReport(try await rig.call("set_value", row: 0, ["value": .string("loud")]))
    #expect(bad.outcome == .refused && bad.code == "set_value_unavailable")
}

@Test func aReadOnlyValueIsRefusedWithAWayForward() async throws {
    let label = FakeComputerElement("AXStaticText", "Total", actions: ["AXShowMenu"])
    let report = ActionReport(try await Rig([label]).call("set_value", row: 0, ["value": .string("1")]))
    #expect(report.outcome == .refused && report.code == "set_value_unavailable" && label.writes.isEmpty)
}

@Test func aPopUpIsOpenedAndItsItemPressed() async throws {
    let blue = FakeComputerElement("AXMenuItem", "Blue", actions: ["AXPress"])
    let popup = FakeComputerElement("AXPopUpButton", "Color", actions: ["AXPress"], [FakeComputerElement("AXMenu", "", [FakeComputerElement("AXMenuItem", "Red", actions: ["AXPress"]), blue])])
    let reply = try await Rig([popup]).call("set_value", row: 0, ["value": .string("blue")])
    #expect(blue.performed == ["AXPress"] && popup.performed == ["AXPress"] && ActionReport(reply).outcome == .sent)
}

@Test func setValueNeedsAToken() async throws {
    let report = ActionReport(try await Rig([]).driver.call("set_value", ["value": .string("x"), "pid": .number(Double(pid))]))
    #expect(report.outcome == .refused && report.code == "invalid_arguments")
}

// MARK: type_text

@Test func textGoesInAsOneSelectedTextWriteAndIsReadBack() async throws {
    let field = FakeComputerElement("AXTextField", "Name", value: "a", actions: ["AXConfirm"])
    field.setSettable([kAXSelectedTextAttribute])
    field.setInsertsText(true)
    let rig = Rig([field])
    let report = ActionReport(try await rig.call("type_text", row: 0, ["text": .string("bc")]))
    #expect(field.writes[kAXSelectedTextAttribute] == "bc" && report.effect == "confirmed" && rig.seen.value.isEmpty)
}

@Test func theFocusedElementTakesTheTextWhenNoTokenIsGiven() async throws {
    let field = FakeComputerElement("AXTextField", "Name", value: "", actions: ["AXConfirm"])
    field.setSettable([kAXSelectedTextAttribute])
    field.setInsertsText(true)
    let rig = Rig([field])
    rig.app.setRelated(kAXFocusedUIElementAttribute, field)
    _ = try await rig.call("type_text", row: nil, ["text": .string("hi")])
    #expect(field.writes[kAXSelectedTextAttribute] == "hi")
}

@Test func aFieldThatDropsTheWriteAndAnElementThatTakesNoneFallToPerCharacterTyping() async throws {
    let dropped = FakeComputerElement("AXTextField", "A", value: "x", actions: ["AXConfirm"])
    dropped.setSettable([kAXSelectedTextAttribute])
    let plain = FakeComputerElement("AXButton", "B", actions: ["AXPress"])
    let rig = Rig([dropped, plain])
    _ = try await rig.call("type_text", row: 0, ["text": .string("t")])
    _ = try await rig.call("type_text", row: 1, ["text": .string("t")])
    #expect(rig.seen.value == ["type_text", "type_text"])
}

@Test func aPixelTargetGoesStraightToThePerCharacterRoute() async throws {
    let rig = Rig([])
    _ = try await rig.driver.call("type_text", ["pid": .number(Double(pid)), "x": .number(3), "y": .number(4), "text": .string("t"), "session": .string("a")])
    #expect(rig.seen.value == ["type_text"])
}

// MARK: invoke_menu

private func menuBar() -> (bar: FakeComputerElement, saveAs: FakeComputerElement, file: FakeComputerElement) {
    let saveAs = FakeComputerElement("AXMenuItem", "Save As\u{2026}", actions: ["AXPress"])
    let file = FakeComputerElement("AXMenuBarItem", "File", actions: ["AXPress", "AXCancel"],
                                   [FakeComputerElement("AXMenu", "", actions: ["AXCancel"], [FakeComputerElement("AXMenuItem", "Open", actions: ["AXPress"]), saveAs])])
    return (FakeComputerElement("AXMenuBar", "", [file]), saveAs, file)
}

@Test func aMenuPathPressesEachLevelAndTheLastItem() async throws {
    let menu = menuBar()
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("file"), .string("Save As...")]), "session": .string("a")])
    #expect(ActionReport(reply).outcome == .sent)
    #expect(menu.file.performed == ["AXPress"] && menu.saveAs.performed == ["AXPress"])
}

@Test func aMissedSegmentListsTheItemsThatAreThereAndClosesWhatWasOpened() async throws {
    let menu = menuBar()
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("File"), .string("Save")]), "session": .string("a")])
    let report = ActionReport(reply)
    #expect(report.outcome == .failed && report.message.contains("Open") && report.message.contains("were closed"))
    #expect(menu.saveAs.performed.isEmpty)
}

@Test func aMissedMenuBarTitleIsRefusedBecauseNothingWasPressed() async throws {
    let menu = menuBar()
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("Edit")]), "session": .string("a")])
    let report = ActionReport(reply)
    #expect(report.outcome == .refused && report.code == "menu_path_unavailable" && report.message.contains("File"))
    #expect(menu.file.performed.isEmpty)
}

@Test func aFailedFinalPressClosesTheMenuItOpened() async throws {
    let menu = menuBar()
    menu.saveAs.setPerformResult(.failed(-25200))
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("File"), .string("Save As...")]), "session": .string("a")])
    #expect(ActionReport(reply).outcome == .failed && reply["content"]?.array?.first?["text"]?.string?.contains("were closed") == true)
}

@Test func menuPathsAreMatchedExactlyThenIgnoringCaseNeverLoosely() {
    #expect(MenuPath.pick(["Open", "open"], "open") == .one(1))
    #expect(MenuPath.pick(["Open", "Open Recent"], "open") == .one(0))
    #expect(MenuPath.pick(["Open", "OPEN"], "oPeN") == .ambiguous)
    #expect(MenuPath.pick(["Open Recent"], "Open") == .absent)
    #expect(MenuPath.pick(["Save As\u{2026}"], "Save As...") == .one(0))
    #expect(MenuPath.normalized([]) != nil && MenuPath.normalized(["File", " "]) != nil && MenuPath.normalized(["File"]) == nil)
}

@Test func aLoneMenuTitleListsItsItemsAndPressesNothing() async throws {
    let menu = menuBar()
    menu.saveAs.edit { $0.enabled = false }
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("file")]), "session": .string("a")])
    let report = ActionReport(reply)
    #expect(report.outcome == .sent && report.menuItems == ["Open", "Save As\u{2026} (off)"])
    #expect(menu.file.performed.isEmpty && menu.saveAs.performed.isEmpty)
}

// MARK: select all

private func textView(_ rig: Rig, selection: NSRange = NSRange(location: 14, length: 0), keepsSelection: Bool = true) -> FakeComputerElement {
    let area = FakeComputerElement("AXTextArea", "Body", value: "Rick test line")
    area.setSettable([kAXSelectedTextRangeAttribute])
    area.setText(selection: selection, fonts: [FontRun(font: "Helvetica", size: 12, length: 14)], keepsSelection: keepsSelection)
    rig.app.setRelated(kAXFocusedUIElementAttribute, area)
    return area
}

private func hotkey(_ rig: Rig, _ keys: [String], _ extra: [String: JSONValue] = [:]) async throws -> JSONValue {
    try await rig.driver.call("hotkey", ["pid": .number(Double(pid)), "window_id": .number(3), "session": .string("a"), "keys": .array(keys.map { .string($0) })].merging(extra) { _, new in new })
}

@Test func selectAllInATextViewIsASelectionReadBackAndSendsNoKeys() async throws {
    let rig = Rig([])
    let area = textView(rig)
    let report = ActionReport(try await hotkey(rig, ["cmd", "a"]))
    #expect(report.outcome == .sent && report.effect == "confirmed" && report.verified == "true" && report.route == "accessibility")
    #expect(area.selected == [NSRange(location: 0, length: 14)] && area.textSelection() == NSRange(location: 0, length: 14))
    #expect(rig.seen.value.isEmpty)
    let command = ActionReport(try await hotkey(rig, ["Command", "A"]))
    #expect(command.effect == "confirmed")
}

@Test func selectAllFallsBackToKeysWhenTheSelectionDoesNotStickOrIsNotAskedFor() async throws {
    let rig = Rig([])
    let stuck = textView(rig, keepsSelection: false)
    _ = try await hotkey(rig, ["cmd", "a"])
    #expect(rig.seen.value == ["hotkey"] && stuck.selected.count == 1, "a write the view drops is not claimed")
    let real = Rig([])
    let area = textView(real)
    _ = try await hotkey(real, ["cmd", "a"], ["delivery_mode": .string("foreground")])
    #expect(real.seen.value == ["hotkey"] && area.selected.isEmpty, "the real keyboard was asked for")
    let other = Rig([])
    _ = textView(other)
    _ = try await hotkey(other, ["cmd", "b"])
    #expect(other.seen.value == ["hotkey"], "only select all is made a selection")
    let button = Rig([])
    button.app.setRelated(kAXFocusedUIElementAttribute, FakeComputerElement("AXButton", "Go", actions: ["AXPress"]))
    _ = try await hotkey(button, ["cmd", "a"])
    #expect(button.seen.value == ["hotkey"], "a focus that is not a text view gets the keys")
}

// MARK: scroll into view

@Test func aScrollThatAsksToRevealScrollsTheElementIntoViewAndSendsNoWheel() async throws {
    let far = FakeComputerElement("AXStaticText", "Footer", value: "Footer", actions: ["AXScrollToVisible"])
    let rig = Rig([far])
    let reply = try await rig.call("scroll", row: 0, ["direction": .string("down"), "reveal": .bool(true)])
    #expect(ActionReport(reply).outcome == .sent && far.performed == ["AXScrollToVisible"] && rig.seen.value.isEmpty)
    let plain = try await rig.call("scroll", row: 0, ["direction": .string("down")])
    #expect(ActionReport(plain).outcome == .sent && far.performed == ["AXScrollToVisible"] && rig.seen.value == ["scroll"], "no reveal, no AX scroll")
}

@Test func anElementThatCannotScrollItselfGetsTheWheel() async throws {
    let list = FakeComputerElement("AXButton", "Row", actions: ["AXPress"])
    let rig = Rig([list])
    _ = try await rig.call("scroll", row: 0, ["direction": .string("down"), "reveal": .bool(true)])
    #expect(list.performed.isEmpty && rig.seen.value == ["scroll"])
}

// MARK: health

@Test func permissionsAreRicksOwnAndNameThePermissionOwner() async throws {
    var host = ComputerHost()
    host.permissions = { ComputerPermissions(accessibility: true, screenRecording: false) }
    let driver = RickComputerDriver(ax: FakeComputerAX(), host: host)
    let data = try #require(try await driver.call("check_permissions", [:])["structuredContent"])
    #expect(data["accessibility"] == .bool(true) && data["screen_recording"] == .bool(false) && data["source"]?["attribution"] == .string("host"))
}

@Test func theHealthReportPassesTheHostIdentityCheckRickAlreadyReads() async throws {
    let reply = try await RickComputerDriver(ax: FakeComputerAX()).call("health_report", ["include": .array([.string("bundle_identity")])])
    let check = try #require(reply["structuredContent"]?["checks"]?.array?.first { $0["name"] == .string("bundle_identity") })
    #expect(check["status"] == .string("pass") && check["data"]?["identity_source"] == .string("parent_application"))
    #expect(check["data"]?["parent_process_id"]?.integer == Int(ProcessInfo.processInfo.processIdentifier))
}

// MARK: invoke_menu with the app in front

private func framedMenu() -> (bar: FakeComputerElement, saveAs: FakeComputerElement, file: FakeComputerElement) {
    let menu = menuBar()
    menu.file.edit { $0.frame = CGRect(x: 10, y: 0, width: 40, height: 20) }
    menu.saveAs.edit { $0.frame = CGRect(x: 10, y: 40, width: 120, height: 20) }
    return menu
}

@Test func aMenuChosenInFrontIsRealClicksOnTheTitleThenTheItemAtTheirAccessibilityFrames() async throws {
    let menu = framedMenu()
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "window_id": .number(3), "path": .array([.string("File"), .string("Save As...")]), "session": .string("a"), "delivery_mode": .string("foreground")])
    let report = ActionReport(reply)
    #expect(report.outcome == .sent && report.delivery == "foreground" && report.route == "cgevent")
    #expect(rig.seen.value == ["click", "click"] && menu.file.performed.isEmpty && menu.saveAs.performed.isEmpty, "clicks, not accessibility presses")
    let points = rig.requests.value.map { ($0["screen_x"]?.double ?? -1, $0["screen_y"]?.double ?? -1) }
    #expect(points.count == 2 && points[0] == (30, 10) && points[1] == (70, 50))
}

@Test func aMenuItemThatIsDisabledOrMissingInFrontIsRefusedAndTheOpenMenuIsClosed() async throws {
    let menu = framedMenu()
    menu.saveAs.edit { $0.enabled = false }
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "window_id": .number(3), "path": .array([.string("File"), .string("Save As...")]), "session": .string("a"), "delivery_mode": .string("foreground")])
    let report = ActionReport(reply)
    #expect(report.outcome == .refused && report.code == "menu_path_unavailable")
    #expect(rig.seen.value == ["click"] && menu.saveAs.performed.isEmpty, "the title was clicked, and the disabled item never was")
}

@Test func aClickThatThrowsWhileChoosingAMenuByClicksClosesTheOpenMenu() async throws {
    struct Failing: RickComputerInput {
        func click(_ request: ComputerInputRequest) async throws -> JSONValue { throw CancellationError() }
    }
    let menu = framedMenu()
    let app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: 3, [])])
    app.setRelated(kAXMenuBarAttribute, menu.bar)
    var host = ComputerHost()
    host.windows = { [WindowRecord(windowID: 3, pid: pid, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 200, height: 100), layer: 0, zIndex: 1, isOnScreen: true)] }
    let driver = RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: Failing(), host: host)
    await #expect(throws: CancellationError.self) {
        try await driver.call("invoke_menu", ["pid": .number(Double(pid)), "window_id": .number(3), "path": .array([.string("File"), .string("Save As...")]), "session": .string("a"), "delivery_mode": .string("foreground")])
    }
    let closed = menu.file.children().flatMap { ($0 as? FakeComputerElement)?.performed ?? [] }
    #expect(closed.contains("AXCancel") || menu.file.performed.contains("AXCancel"), "the menu the click may have opened is dismissed")
}

@Test func aTakeoverTheInputReportsPausesTheChatTurnAndTheEndOfTheSessionLiftsIt() async throws {
    struct Taken: RickComputerInput {
        func click(_ request: ComputerInputRequest) async throws -> JSONValue { ComputerRefusal.userTookOver(["delivered_chars": .int(3)]).reply }
    }
    let driver = RickComputerDriver(input: Taken())
    let reply = try await driver.call("click", ["pid": .number(Double(pid)), "window_id": .number(3), "x": .number(1), "y": .number(1)])
    #expect(reply["structuredContent"]?["reason"]?.string == "user_took_over" && reply["structuredContent"]?["delivered_chars"] == .number(3))
    #expect(TaskControl.shared.hold(for: TaskControl.chat)?.reason == .hand)
    await driver.close()
    #expect(TaskControl.shared.hold(for: TaskControl.chat) == nil)

    let recorded = RickComputerDriver(input: Taken())
    _ = try await TaskControl.$task.withValue("recorded-chat-turn") { try await recorded.call("click", ["pid": .number(Double(pid)), "window_id": .number(3), "x": .number(1), "y": .number(1)]) }
    #expect(TaskControl.shared.hold(for: TaskControl.chat)?.reason == .hand && TaskControl.shared.hold(for: "recorded-chat-turn") == nil, "a recorded chat turn is held under chat")
    let key = TaskControl.shared.holdKey("recorded-chat-turn")
    #expect(key == TaskControl.chat)
    let parked = Task { try await TaskControl.shared.checkpoint(key, clock: nil) }
    while TaskControl.shared.hold(for: TaskControl.chat)?.parked != true { await Task.yield() }
    TaskControl.shared.release(TaskControl.chat)
    #expect(try await parked.value)
    await recorded.close()
}

@Test func onlyAnActThatWentOutInTheBackgroundLetsTheTakeoverWatchGo() async throws {
    final class Counting: RickComputerInput, @unchecked Sendable {
        let delivery: String
        let done = OSAllocatedUnfairLock(initialState: 0)
        init(delivery: String) { self.delivery = delivery }
        func click(_ request: ComputerInputRequest) async throws -> JSONValue { ComputerReply.action("Clicked.", effect: "unverifiable", route: "cgevent", delivery: delivery) }
        func backgroundActDone() async { done.withLock { $0 += 1 } }
    }
    let args: [String: JSONValue] = ["pid": .number(Double(pid)), "window_id": .number(3), "x": .number(1), "y": .number(1)]
    let background = Counting(delivery: "background"), foreground = Counting(delivery: "foreground")
    _ = try await RickComputerDriver(input: background).call("click", args)
    _ = try await RickComputerDriver(input: foreground).call("click", args)
    #expect(background.done.withLock { $0 } == 1 && foreground.done.withLock { $0 } == 0)
}
