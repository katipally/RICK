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
    let shows: LockedBox<[String]>
    func show(_ action: CursorAction, at point: CGPoint?) async { shows.set(shows.value + [String("\(action)".prefix { $0 != "(" })]) }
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
    let shows = LockedBox<[String]>([])
    let app: FakeComputerElement

    init(_ children: [FakeComputerElement], menuBar: FakeComputerElement? = nil) {
        app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: 3, children)])
        if let menuBar { app.setRelated(kAXMenuBarAttribute, menuBar) }
        var host = ComputerHost()
        host.windows = { [WindowRecord(windowID: 3, pid: pid, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 200, height: 100), layer: 0, zIndex: 1, isOnScreen: true)] }
        driver = RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: Recorder(seen: seen, requests: requests, shows: shows), host: host)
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

@Test func aClickWithoutATokenGoesToThePointerRoute() async throws {
    let rig = Rig([])
    _ = try await rig.driver.call("click", ["pid": .number(Double(pid)), "x": .number(5), "y": .number(5), "session": .string("a")])
    #expect(rig.seen.value == ["click"])
}

@Test func aLeftClickOnAnElementGoesOutAsEventsAndNeverPressesIt() async throws {
    let save = FakeComputerElement("AXButton", "Save", actions: ["AXPress"])
    let rig = Rig([save])
    _ = try await rig.call("click", row: 0)
    #expect(save.performed.isEmpty && rig.seen.value == ["click"])
}

@Test func typingGoesOutAsKeysAndSkipsTheAccessibilityWrite() async throws {
    let field = FakeComputerElement("AXTextField", "Name", value: "a", actions: ["AXConfirm"])
    field.setSettable([kAXSelectedTextAttribute])
    field.setInsertsText(true)
    let rig = Rig([field])
    let reply = try await rig.call("type_text", row: 0, ["text": .string("Rick")])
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

@Test func aValueWrittenToWebContentIsNeverConfirmed() async throws {
    let page = FakeComputerElement("AXWebArea", "Page")
    let field = FakeComputerElement("AXTextField", "Search", actions: ["AXConfirm"])
    field.setSettable([kAXValueAttribute])
    field.setRelated(kAXParentAttribute, page)
    let report = ActionReport(try await Rig([field]).call("set_value", row: 0, ["value": .string("Rick")]))
    #expect(field.writes[kAXValueAttribute] == "Rick" && report.effect == "unverifiable", "an echoed AXValue is not what the page shows")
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

@Test func setValueNeverReplacesTheTextOfAFilledTextAreaButFillsAnEmptyOneAndAnySingleLineField() async throws {
    let notes = FakeComputerElement("AXTextArea", "Body", value: "old notes")
    notes.setSettable([kAXValueAttribute])
    let refused = ActionReport(try await Rig([notes]).call("set_value", row: 0, ["value": .string("hello world")]))
    #expect(refused.outcome == .refused && refused.code == "set_value_would_replace" && refused.message.contains("9 characters") && refused.message.contains("Cmd-N") && notes.writes.isEmpty)

    let blank = FakeComputerElement("AXTextArea", "Body", value: " \n")
    blank.setSettable([kAXValueAttribute])
    #expect(ActionReport(try await Rig([blank]).call("set_value", row: 0, ["value": .string("hello world")])).outcome == .sent && blank.writes[kAXValueAttribute] == "hello world")

    let field = FakeComputerElement("AXTextField", "Search", value: "previous query")
    field.setSettable([kAXValueAttribute])
    #expect(ActionReport(try await Rig([field]).call("set_value", row: 0, ["value": .string("new query")])).effect == "confirmed" && field.writes[kAXValueAttribute] == "new query")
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

@Test func aFieldThatDropsTheWriteAndAnElementThatTakesNoneFallToPerCharacterTyping() async throws {
    let dropped = FakeComputerElement("AXTextField", "A", value: "x", actions: ["AXConfirm"])
    dropped.setSettable([kAXSelectedTextAttribute])
    let plain = FakeComputerElement("AXButton", "B", actions: ["AXPress"])
    let rig = Rig([dropped, plain])
    _ = try await rig.call("type_text", row: 0, ["text": .string("t")])
    _ = try await rig.call("type_text", row: 1, ["text": .string("t")])
    #expect(rig.seen.value == ["type_text", "type_text"])
}

@Test func textForWebContentIsTypedAsKeysAfterAFocusClickAndNeverWrittenThroughAccessibility() async throws {
    let page = FakeComputerElement("AXWebArea", "Page")
    let composer = FakeComputerElement("AXTextField", "Message", actions: ["AXConfirm"])
    composer.setSettable([kAXSelectedTextAttribute])
    composer.setInsertsText(true)
    composer.setRelated(kAXParentAttribute, page)
    let rig = Rig([composer])
    _ = try await rig.call("type_text", row: 0, ["text": .string("hello")])
    #expect(composer.writes.isEmpty && rig.seen.value == ["type_text"])
    #expect(rig.requests.value.first?["element_token"] != nil, "the input route takes the element, clicks it for focus, then sends keys")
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

@Test func aMenuPathWithoutTheEllipsisPressesTheItemThatHasIt() async throws {
    let menu = menuBar()
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("File"), .string("Save As")]), "session": .string("a")])
    #expect(ActionReport(reply).outcome == .sent && menu.saveAs.performed == ["AXPress"])
}

@Test func aMissedSegmentListsTheItemsThatAreThereAndClosesWhatWasOpened() async throws {
    let menu = menuBar()
    let rig = Rig([], menuBar: menu.bar)
    let reply = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "path": .array([.string("File"), .string("Print")]), "session": .string("a")])
    let report = ActionReport(reply)
    #expect(report.outcome == .failed && report.message.contains("Open") && report.message.contains("were closed"))
    #expect(menu.saveAs.performed.isEmpty)
}

@Test func aMissedItemSuggestsTheFullPathsOfItemsWithThatTitleAndMarksSubmenus() {
    func item(_ title: String, _ kids: [FakeComputerElement] = []) -> FakeComputerElement {
        FakeComputerElement("AXMenuItem", title, actions: ["AXPress"], kids.isEmpty ? [] : [FakeComputerElement("AXMenu", "", kids)])
    }
    let format = FakeComputerElement("AXMenuBarItem", "Format", actions: ["AXPress"], [FakeComputerElement("AXMenu", "", [item("Title"), item("Font", [item("Bold"), item("Italic")]), item("Heading")])])
    let view = FakeComputerElement("AXMenuBarItem", "View", actions: ["AXPress"], [FakeComputerElement("AXMenu", "", [item("Zoom", [item("Reset")])])])
    let app = FakeComputerElement("AXApplication")
    app.setRelated(kAXMenuBarAttribute, FakeComputerElement("AXMenuBar", "", [format, view]))
    guard case .failed(let said, _) = MenuPath.invoke(app: app, path: ["Format", "bold"]) else { Issue.record("expected a miss"); return }
    #expect(said.contains("\"Font >\"") && said.contains("\"Title\"") && !said.contains("\"Title >\""), "\(said)")
    #expect(said.contains("Did you mean Format > Font > Bold?"), "\(said)")
    guard case .failed(let none, _) = MenuPath.invoke(app: app, path: ["Format", "Strikethrough"]) else { Issue.record("expected a miss"); return }
    #expect(!none.contains("Did you mean"), "\(none)")
    #expect(MenuPath.paths(to: "reset", in: app.element(kAXMenuBarAttribute)!) == ["View > Zoom > Reset"])
}

@Test func theSearchForAMissedMenuItemReadsABoundedNumberOfItems() {
    let many = (0..<MenuPath.searchItems * 2).map { FakeComputerElement("AXMenuItem", "Item \($0)", actions: ["AXPress"]) }
    let last = FakeComputerElement("AXMenuItem", "Target", actions: ["AXPress"])
    let bar = FakeComputerElement("AXMenuBar", "", [FakeComputerElement("AXMenuBarItem", "Big", [FakeComputerElement("AXMenu", "", many + [last])])])
    #expect(MenuPath.paths(to: "Target", in: bar).isEmpty, "past the item cap nothing more is read")
    let deep = FakeComputerElement("AXMenuItem", "Deep", actions: ["AXPress"])
    let nest = FakeComputerElement("AXMenuBar", "", [FakeComputerElement("AXMenuBarItem", "A", [FakeComputerElement("AXMenu", "", [FakeComputerElement("AXMenuItem", "B", [FakeComputerElement("AXMenu", "", [FakeComputerElement("AXMenuItem", "C", [FakeComputerElement("AXMenu", "", [deep])])])])])])])
    #expect(MenuPath.paths(to: "Deep", in: nest).isEmpty, "deeper than \(MenuPath.searchDepth) levels is not searched")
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

@Test func menuPathsAreMatchedExactlyThenByStemThenByUniquePrefix() {
    #expect(MenuPath.pick(["Open", "open"], "open") == .one(1))
    #expect(MenuPath.pick(["Open", "Open Recent"], "open") == .one(0))
    #expect(MenuPath.pick(["Open", "OPEN"], "oPeN") == .ambiguous)
    #expect(MenuPath.pick(["Save As\u{2026}"], "Save As...") == .one(0))
    #expect(MenuPath.pick(["Open Recent", "New\u{2026}"], "New") == .one(1) && MenuPath.pick(["New\u{2026}"], "new...") == .one(0) && MenuPath.pick(["New"], "New\u{2026}") == .one(0))
    #expect(MenuPath.pick(["New Window", "New\u{2026}", "New"], "New") == .one(2), "an exact title beats a stem, and a stem beats a prefix")
    #expect(MenuPath.pick(["New Window", "New Tab"], "New") == .ambiguous)
    #expect(MenuPath.pick(["Open Recent"], "Open") == .one(0) && MenuPath.pick(["Open Recent"], "Close") == .absent && MenuPath.pick(["Open"], "Open Recent") == .absent)
    #expect(MenuPath.pick(["", "Open"], "\u{2026}") == .absent)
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

// MARK: click variants and sliders

@Test func aRightClickOnAnElementAsksForItsContextMenuAndOtherwiseGoesOutAsEvents() async throws {
    let row = FakeComputerElement("AXRow", "Item", actions: ["AXShowMenu"])
    let rig = Rig([row])
    let report = ActionReport(try await rig.call("click", row: 0, ["button": .string("right")]))
    #expect(row.performed == ["AXShowMenu"] && rig.seen.value.isEmpty && report.routeName == "ax" && report.verdictEffect == "unverifiable")

    let plain = FakeComputerElement("AXButton", "Save", actions: ["AXPress"])
    let other = Rig([plain])
    _ = try await other.call("click", row: 0, ["button": .string("right")])
    #expect(plain.performed.isEmpty && other.seen.value == ["click"] && other.requests.value.last?["button"] == .string("right"), "no menu to ask for, so the right button is posted")
}

@Test func aDoubleOrModifiedClickOnAnElementIsPostedBecauseAPressCannotMeanIt() async throws {
    let save = FakeComputerElement("AXButton", "Save", actions: ["AXPress"])
    let rig = Rig([save])
    _ = try await rig.call("click", row: 0, ["count": .number(2)])
    _ = try await rig.call("click", row: 0, ["modifier": .array([.string("cmd")])])
    #expect(save.performed.isEmpty && rig.seen.value == ["click", "click"])
    #expect(rig.requests.value.first?["count"] == .number(2) && rig.requests.value.last?["modifier"] == .array([.string("cmd")]))
}

@Test func aScrollOnASliderStepsItThroughIncrementAndDecrementAndReadsTheValueBack() async throws {
    let slider = FakeComputerElement("AXSlider", "Volume", actions: ["AXIncrement", "AXDecrement"])
    let level = LockedBox(4)
    slider.setControl(ControlState(value: "4"))
    slider.onPerform { action in
        level.set(level.value + (action == "AXIncrement" ? 1 : -1))
        slider.setControl(ControlState(value: String(level.value)))
    }
    let rig = Rig([slider])
    let up = ActionReport(try await rig.call("scroll", row: 0, ["direction": .string("up"), "amount": .number(3)]))
    #expect(slider.performed == ["AXIncrement", "AXIncrement", "AXIncrement"] && up.effect == "confirmed" && rig.seen.value.isEmpty)
    let down = ActionReport(try await rig.call("scroll", row: 0, ["direction": .string("left")]))
    #expect(slider.performed.suffix(1) == ["AXDecrement"] && down.effect == "confirmed" && slider.controlState().value == "6")

    let stuck = FakeComputerElement("AXSlider", "Max", actions: ["AXIncrement"])
    stuck.setControl(ControlState(value: "10"))
    #expect(ActionReport(try await Rig([stuck]).call("scroll", row: 0, ["direction": .string("up")])).verdictEffect == "suspected_noop")

    let area = FakeComputerElement("AXButton", "List", actions: ["AXPress"])
    let wheel = Rig([area])
    let reply = try await wheel.call("scroll", row: 0, ["direction": .string("down")])
    #expect(wheel.seen.value == ["scroll"], "an element with no step action gets the wheel: \(reply)")
}

// MARK: One cursor, drawn for every action

@Test func theAgentCursorIsDrawnForEveryKindOfAccessibilityAction() async throws {
    let frame = CGRect(x: 20, y: 20, width: 60, height: 20)
    let field = FakeComputerElement("AXTextField", "Name", frame: frame)
    field.setSettable([kAXValueAttribute])
    let slider = FakeComputerElement("AXSlider", "Volume", actions: ["AXIncrement", "AXDecrement"], frame: frame)
    slider.setControl(ControlState(value: "4"))
    let row = FakeComputerElement("AXRow", "Item", actions: ["AXShowMenu"], frame: frame)
    let menu = menuBar()
    menu.file.edit { $0.frame = CGRect(x: 10, y: 0, width: 40, height: 20) }
    menu.saveAs.edit { $0.frame = CGRect(x: 10, y: 40, width: 120, height: 20) }
    let rig = Rig([field, slider, row], menuBar: menu.bar)
    _ = textView(rig)
    _ = try await rig.call("set_value", row: 0, ["value": .string("Rick")])
    #expect(rig.shows.value.suffix(1) == ["value"])
    _ = try await rig.call("scroll", row: 1, ["direction": .string("up")])
    #expect(rig.shows.value.suffix(1) == ["scroll"])
    _ = try await rig.call("click", row: 2, ["button": .string("right")])
    #expect(rig.shows.value.suffix(1) == ["menu"])
    _ = try await rig.driver.call("invoke_menu", ["pid": .number(Double(pid)), "window_id": .number(3), "path": .array([.string("File"), .string("Save As...")]), "session": .string("a")])
    #expect(rig.shows.value.suffix(1) == ["menu"])
    _ = try await hotkey(rig, ["cmd", "a"])
    #expect(rig.shows.value.suffix(1) == ["keys"])
    #expect(rig.seen.value.isEmpty, "none of these sent a gesture, and each still drew the cursor")
}
