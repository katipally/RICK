import ApplicationServices
import CoreGraphics
import Foundation
import Testing
import os
@testable import RChat
@testable import RComputer

private let appPID: pid_t = 500
private let windowID = 10
private let targetBounds = CGRect(x: 100, y: 100, width: 800, height: 600)

private func record(_ id: Int, pid: pid_t = appPID, app: String = "Numbers", title: String = "", bounds: CGRect = targetBounds, layer: Int = 0, z: Int, onScreen: Bool = true, alpha: Double = 1) -> WindowRecord {
    WindowRecord(windowID: id, pid: pid, appName: app, title: title, bounds: bounds, layer: layer, zIndex: z, isOnScreen: onScreen, alpha: alpha)
}

/// The machine as a test scripts it: the window list and how often it was read.
private final class Machine: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (list: [WindowRecord](), reads: 0, bundles: [pid_t: String]()))
    init(_ list: [WindowRecord]) { state.withLock { $0.list = list } }
    var list: [WindowRecord] { get { state.withLock { $0.list } } set { state.withLock { $0.list = newValue } } }
    var reads: Int { state.withLock { $0.reads } }
    func bundle(_ pid: pid_t, _ id: String) { state.withLock { $0.bundles[pid] = id } }

    var host: ComputerHost {
        var host = ComputerHost()
        host.windows = { [self] in state.withLock { $0.reads += 1; return $0.list } }
        host.bundleID = { [self] pid in state.withLock { $0.bundles[pid] } }
        return host
    }
}

private struct Rig {
    let machine: Machine
    let target = FakeComputerElement("AXWindow", "Main", window: windowID)
    var otherWindows: [FakeComputerElement] = []
    var trusted = true

    init(_ list: [WindowRecord]) { machine = Machine(list) }

    func prepare(point: CGPoint? = nil) async -> TargetPreparation {
        let app = FakeComputerElement("AXApplication")
        app.setList(kAXWindowsAttribute, [target] + otherWindows)
        let preparer = TargetPreparer(host: machine.host, ax: FakeComputerAX(trusted: trusted, apps: [appPID: app]), own: 1, pause: { _ in })
        return await preparer.prepare(pid: appPID, window: windowID, point: point)
    }
}

private let aim = CGPoint(x: 300, y: 300)

// MARK: Reaching the window

@Test func aWindowInReachWithNothingAboveItCostsOneWindowListRead() async {
    let rig = Rig([record(windowID, title: "Main", z: 5), record(11, pid: 9, app: "Finder", bounds: CGRect(x: 0, y: 0, width: 50, height: 50), z: 2)])
    let result = await rig.prepare(point: aim)
    #expect(result.isClear && result.text.isEmpty && !result.stopsAct && result.json["fixed"] == nil)
    #expect(rig.machine.reads == 1)
}

@Test func aWindowOffScreenIsLeftAloneForTheCallerToBringForward() async {
    let rig = Rig([record(windowID, z: 5, onScreen: false), cover])
    #expect(await rig.prepare(point: aim).isClear)
    #expect(rig.target.performed.isEmpty && rig.machine.reads == 1)
}

@Test func aWindowThatIsNotListedLeavesTheActToRefuseItself() async {
    let result = await Rig([record(99, z: 1)]).prepare(point: aim)
    #expect(result == TargetPreparation())
}

// MARK: Covered

private extension WindowRecord {
    func withZ(_ z: Int) -> WindowRecord { var copy = self; copy.zIndex = z; return copy }
}

private let cover = record(20, pid: 9, app: "Brave", title: "Docs", bounds: CGRect(x: 200, y: 200, width: 300, height: 300), z: 9)

@Test func aWindowAboveTheTargetOnTheAimedSpotIsReportedAfterTheTargetWasRaised() async {
    let rig = Rig([record(windowID, z: 5), cover])
    let result = await rig.prepare(point: aim)
    #expect(rig.target.performed == ["AXRaise"])
    guard case .occluded(let by)? = result.blockers.first else { Issue.record("no occluder: \(result)"); return }
    #expect(by.owner == "Brave" && by.title == "Docs" && by.window == 20 && by.bounds == cover.bounds && by.pid == 9)
    #expect(!result.stopsAct && result.text.contains("Brave") && result.text.contains("covers that spot"))
}

@Test func aWindowThatDoesNotReachTheAimedSpotOrSitsBelowTheTargetIsNotInTheWay() async {
    let rig = Rig([record(windowID, z: 5), cover])
    #expect(await rig.prepare(point: CGPoint(x: 700, y: 120)).isClear)
    #expect(rig.target.performed.isEmpty, "nothing covered, so nothing was raised")
    #expect(await Rig([record(windowID, z: 5), record(20, pid: 9, bounds: targetBounds, z: 1)]).prepare(point: aim).isClear)
}

@Test func withoutAPointOnlyAWindowHidingMostOfTheTargetCounts() async {
    #expect(await Rig([record(windowID, z: 5), cover]).prepare().isClear, "a quarter of the target is not most of it")
    let big = record(21, pid: 9, app: "Brave", bounds: CGRect(x: 100, y: 100, width: 800, height: 400), z: 9)
    #expect(await Rig([record(windowID, z: 5), big]).prepare().blockers.count == 1)
}

@Test func theDockTheMenuBarRicksOwnOverlayAndFaintWindowsNeverCoverAnything() async {
    let rig = Rig([record(windowID, z: 5),
                   record(30, pid: 8, app: "Dock", bounds: targetBounds, layer: 20, z: 9), record(31, pid: 8, app: "Window Server", bounds: targetBounds, layer: 25, z: 9),
                   record(32, pid: 1, app: "Rick", bounds: targetBounds, z: 9), record(33, pid: 9, bounds: targetBounds, z: 9, alpha: 0.02), record(34, pid: 9, bounds: CGRect(x: 250, y: 250, width: 1, height: 1), z: 9)])
    #expect(await rig.prepare(point: aim).isClear)
}

@Test func aBrowsersTabStripDrawnAsItsOwnWindowIsPartOfTheTargetNotAnOccluder() async {
    let strip = record(40, title: "", bounds: CGRect(x: 100, y: 70, width: 800, height: 34), z: 9)
    #expect(await Rig([record(windowID, title: "Main", z: 5), strip]).prepare(point: CGPoint(x: 300, y: 90)).isClear)
}

@Test func aRaiseThatClearsTheSpotLeavesNoBlocker() async {
    let rig = Rig([record(windowID, z: 5), cover])
    let machine = rig.machine
    rig.target.onPerform { _ in machine.list = [record(windowID, z: 12), cover] }
    let result = await rig.prepare(point: aim)
    #expect(result.isClear && machine.reads == 2)
}

// MARK: The app's own sheets and panels

@Test func aSheetIsAnAppModalWithItsDefaultButtonForReturn() async {
    let sheetWindow = record(50, title: "", bounds: CGRect(x: 200, y: 100, width: 400, height: 200), z: 9)
    let rig = Rig([record(windowID, title: "Main", z: 5), sheetWindow])
    let sheet = FakeComputerElement("AXSheet", "Save changes?", window: 50)
    sheet.setRelated("AXDefaultButton", FakeComputerElement("AXButton", "Save"))
    rig.target.setList("AXSheets", [sheet])
    let result = await rig.prepare(point: aim)
    #expect(result.blockers == [.appModal(title: "Save changes?", defaultButton: "Save", bounds: sheetWindow.bounds)], "\(result)")
    #expect(result.json["blockers"]?.array?.first?["bounds"] == .rect(sheetWindow.bounds), "the tool says where the sheet is so an act inside it can be told from one behind it")
    #expect(result.stopsAct && result.text.contains("Return") && result.text.contains("\"Save\"") && result.text.contains("Escape"))
    #expect(result.text.contains("\"Save changes?\"") && result.text.contains("(400x200)"), "the refusal names the window and its size: \(result.text)")
}

private let popover = CGRect(x: 250, y: 150, width: 300, height: 200)

@Test func anUntitledWindowOfTheAppThatAccessibilityDoesNotConfirmAsModalNeverBlocksTheAct() async {
    // Notes put an untitled window over the note after a click; a dialog subrole alone is how apps mark popovers and hover cards too.
    var rig = Rig([record(windowID, title: "Main", z: 5), record(47696, title: "", bounds: popover, z: 9)])
    rig.otherWindows = [FakeComputerElement("AXWindow", "", subrole: kAXSystemDialogSubrole, window: 47696)]
    let beside = await rig.prepare(point: CGPoint(x: 700, y: 120))
    #expect(beside.isClear, "\(beside)")
    let under = await rig.prepare(point: aim)
    #expect(under.isClear, "on the aimed spot it is the app's own window, which is the target: \(under)")
    #expect(await rig.prepare().isClear, "a key aims at no spot and the window hides little of the target")

    var plain = Rig([record(windowID, title: "Main", z: 5), record(47697, title: "", bounds: popover, z: 9)])
    plain.otherWindows = [FakeComputerElement("AXWindow", "", subrole: kAXFloatingWindowSubrole, window: 47697)]
    #expect(await plain.prepare(point: CGPoint(x: 700, y: 120)).isClear)
    plain.trusted = false
    #expect(await plain.prepare(point: CGPoint(x: 700, y: 120)).isClear, "without accessibility an untitled window at the app's level is not a dialog")
}

@Test func anUntitledWindowIsAnAppModalWhenAccessibilityConfirmsItAndTheRefusalNamesItsSizeAndButton() async {
    var dialog = Rig([record(windowID, title: "Main", z: 5), record(60001, title: "", bounds: popover, z: 9)])
    let alert = FakeComputerElement("AXWindow", "", subrole: kAXDialogSubrole, window: 60001)
    alert.setRelated("AXDefaultButton", FakeComputerElement("AXButton", "OK"))
    dialog.otherWindows = [alert]
    let withButton = await dialog.prepare(point: aim)
    #expect(withButton.blockers == [.appModal(title: "", defaultButton: "OK", bounds: popover)], "\(withButton)")
    #expect(withButton.text.contains("an untitled window (300x200)") && withButton.text.contains("\"OK\""), "\(withButton.text)")

    var flagged = Rig([record(windowID, title: "Main", z: 5), record(60002, title: "", bounds: popover, z: 9)])
    let modal = FakeComputerElement("AXWindow", "", subrole: kAXStandardWindowSubrole, window: 60002)
    modal.setAttribute("AXModal", "1")
    flagged.otherWindows = [modal]
    #expect(await flagged.prepare(point: aim).blockers == [.appModal(title: "", defaultButton: nil, bounds: popover)])

    var panel = Rig([record(windowID, title: "Main", z: 5), record(60003, title: "", bounds: popover, layer: TargetPreparer.modalPanelLevel, z: 9)])
    panel.otherWindows = [FakeComputerElement("AXWindow", "", subrole: kAXSystemDialogSubrole, window: 60003)]
    #expect(await panel.prepare(point: aim).blockers == [.appModal(title: "", defaultButton: nil, bounds: popover)], "a dialog subrole at the modal-panel level is a modal")
}

@Test func aPanelOfTheAppThatAccessibilityMarksAsADialogIsAnAppModal() async {
    // Numbers' What's New panel is a window of the app above the document.
    var rig = Rig([record(windowID, title: "Untitled", z: 5), record(51, title: "What's New in Numbers", bounds: CGRect(x: 250, y: 150, width: 500, height: 400), z: 9)])
    let panel = FakeComputerElement("AXWindow", "What's New in Numbers", subrole: kAXDialogSubrole, window: 51)
    panel.setRelated("AXDefaultButton", FakeComputerElement("AXButton", "Continue"))
    rig.otherWindows = [panel]
    let result = await rig.prepare(point: aim)
    #expect(result.blockers == [.appModal(title: "What's New in Numbers", defaultButton: "Continue", bounds: CGRect(x: 250, y: 150, width: 500, height: 400))], "\(result)")
}

@Test func aWindowThatReportsAXModalIsAnAppModalAndOneAwayFromTheTargetIsNot() async {
    var rig = Rig([record(windowID, title: "Untitled", z: 5), record(55, title: "Export", bounds: CGRect(x: 250, y: 150, width: 300, height: 200), z: 9), record(56, title: "Far", bounds: CGRect(x: 2000, y: 150, width: 300, height: 200), layer: 3, z: 8)])
    let near = FakeComputerElement("AXWindow", "Export", subrole: kAXFloatingWindowSubrole, window: 55)
    near.setAttribute("AXModal", "1")
    rig.otherWindows = [near, FakeComputerElement("AXWindow", "Far", subrole: kAXSystemDialogSubrole, window: 56)]
    #expect(await rig.prepare(point: aim).blockers == [.appModal(title: "Export", defaultButton: nil, bounds: CGRect(x: 250, y: 150, width: 300, height: 200))])
}

@Test func anAppWithASheetOrAModalWindowHasABlockingSheetAndAPlainOneDoesNot() {
    func check(trusted: Bool = true, _ configure: (FakeComputerElement) -> Void) -> Bool {
        let app = FakeComputerElement("AXApplication")
        let window = FakeComputerElement("AXWindow", "Main", window: windowID)
        configure(window)
        app.setList(kAXWindowsAttribute, [window])
        return TargetPreparer.hasBlockingSheet(pid: appPID, ax: FakeComputerAX(trusted: trusted, apps: [appPID: app]))
    }
    #expect(!check { _ in })
    #expect(check { $0.setList("AXSheets", [FakeComputerElement("AXSheet", "Save changes?")]) })
    #expect(check { $0.setAttribute("AXModal", "1") })
    #expect(!check(trusted: false) { $0.setAttribute("AXModal", "1") }, "without Accessibility nothing is known, so nothing is refused")
}

@Test func aFloatingPaletteDoesNotBlockAndIsTheAppsOwnWhereverItIs() async {
    let fonts = record(57, title: "Fonts", bounds: CGRect(x: 250, y: 250, width: 200, height: 200), layer: 3, z: 9)
    var rig = Rig([record(windowID, z: 5), fonts])
    rig.otherWindows = [FakeComputerElement("AXWindow", "Fonts", subrole: kAXFloatingWindowSubrole, window: 57)]
    let covering = await rig.prepare(point: aim)
    #expect(covering.isClear, "\(covering)")
    let beside = await rig.prepare(point: CGPoint(x: 700, y: 120))
    #expect(beside.isClear, "\(beside)")
}

@Test func aWindowAtTheModalPanelLevelAccessibilityDidNotDescribeIsAnAppModalAndOneAtTheFloatingLevelIsNot() async {
    let alert = CGRect(x: 250, y: 150, width: 300, height: 200)
    let result = await Rig([record(windowID, z: 5), record(52, title: "Delete?", bounds: alert, layer: TargetPreparer.modalPanelLevel, z: 9)]).prepare(point: aim)
    #expect(result.blockers == [.appModal(title: "Delete?", defaultButton: nil, bounds: alert)], "\(result)")
    let palette = await Rig([record(windowID, z: 5), record(58, title: "Fonts", bounds: alert, layer: 3, z: 9)]).prepare(point: CGPoint(x: 700, y: 120))
    #expect(palette.isClear, "\(palette)")
}

@Test func anotherStandardWindowOfTheAppOnTheSpotIsNeitherAnOccluderNorAModal() async {
    var rig = Rig([record(windowID, title: "A", z: 5), record(53, title: "B", bounds: CGRect(x: 200, y: 200, width: 300, height: 300), z: 9)])
    rig.otherWindows = [FakeComputerElement("AXWindow", "B", subrole: kAXStandardWindowSubrole, window: 53)]
    let result = await rig.prepare(point: aim)
    #expect(result.isClear, "\(result)")
}

@Test func aSheetOfTheTargetAppOnTopOfTheSpotIsNotCoveredByAnotherAppsWindowBehindIt() async {
    let finder = record(61, pid: 9, app: "Finder", title: "scratchpad", bounds: CGRect(x: 150, y: 150, width: 500, height: 400), z: 7)
    let sheetWindow = record(50, bounds: CGRect(x: 200, y: 100, width: 400, height: 300), z: 9)
    let rig = Rig([record(windowID, title: "Main", z: 5), finder, sheetWindow])
    let sheet = FakeComputerElement("AXSheet", "Save", window: 50)
    rig.target.setList("AXSheets", [sheet])
    let result = await rig.prepare(point: aim)
    #expect(!result.blockers.contains { if case .occluded = $0 { true } else { false } } && rig.target.performed.isEmpty, "\(result)")
    let above = await Rig([record(windowID, title: "Main", z: 5), sheetWindow, finder.withZ(12)]).prepare(point: aim)
    #expect(above.blockers.compactMap { if case .occluded(let by) = $0 { by.owner } else { nil } } == ["Finder"], "another app on top at the spot still covers it: \(above)")
}

@Test func withoutAccessibilityAnotherAppsWindowAtTheSameLevelIsOnlyAnOccluder() async {
    var rig = Rig([record(windowID, z: 5), record(54, pid: 9, title: "B", bounds: CGRect(x: 200, y: 200, width: 300, height: 300), z: 9)])
    rig.trusted = false
    #expect(await rig.prepare(point: aim).blockers.map(\.kind) == ["occluded"] && rig.target.performed.isEmpty, "no accessibility, so no raise either")
}

// MARK: System dialogs

@Test func aPermissionPromptIsATypedBlockerRickNeverAnswers() async {
    let rig = Rig([record(windowID, z: 5), record(60, pid: 70, app: "UserNotificationCenter", title: "\"Numbers\" would like to access Documents", bounds: CGRect(x: 500, y: 400, width: 260, height: 220), z: 20)])
    let result = await rig.prepare(point: aim)
    #expect(result.blockers == [.systemPrompt(owner: "UserNotificationCenter", title: "\"Numbers\" would like to access Documents")])
    #expect(result.mustAskUser && result.stopsAct && result.text.contains("Rick never answers") && result.text.contains("ask the user"))
    #expect(result.json["must_ask_user"] == .bool(true))
}

@Test func everySystemPromptAgentIsKnownByNameAndByBundleId() async {
    for owner in ["SecurityAgent", "universalAccessAuthWarn", "CoreServicesUIAgent", "coreautha"] {
        let rig = Rig([record(windowID, z: 5), record(61, pid: 71, app: owner, bounds: CGRect(x: 0, y: 0, width: 300, height: 200), z: 20)])
        #expect(await rig.prepare(point: aim).mustAskUser, "\(owner)")
    }
    for bundle in KnownApps.permissionPrompts {
        let rig = Rig([record(windowID, z: 5), record(62, pid: 72, app: "Localized name", bounds: CGRect(x: 0, y: 0, width: 300, height: 200), z: 20)])
        rig.machine.bundle(72, bundle)
        #expect(await rig.prepare(point: aim).mustAskUser, "\(bundle)")
    }
    let banner = Rig([record(windowID, z: 5), record(63, pid: 73, app: "NotificationCenter", bounds: CGRect(x: 600, y: 0, width: 300, height: 80), layer: 23, z: 20)])
    banner.machine.bundle(73, "com.apple.notificationcenterui")
    #expect(await banner.prepare(point: aim).isClear, "a notification banner is not a dialog")
}

@Test func aSystemDialogIsReportedEvenWhenTheWindowIsOffScreen() async {
    let rig = Rig([record(windowID, z: 5, onScreen: false), record(64, pid: 74, app: "SecurityAgent", bounds: CGRect(x: 0, y: 0, width: 300, height: 200), z: 20)])
    let result = await rig.prepare()
    #expect(result.blockers == [.systemPrompt(owner: "SecurityAgent", title: "")])
    #expect(result.text.contains("system dialog"))
}

// MARK: The driver's tool

@Test func thePrepareTargetToolReturnsTheTypedBlockersAsJSON() async throws {
    let rig = Rig([record(windowID, z: 5), cover])
    let app = FakeComputerElement("AXApplication")
    app.setList(kAXWindowsAttribute, [rig.target])
    let driver = RickComputerDriver(ax: FakeComputerAX(apps: [appPID: app]), host: rig.machine.host)
    let reply = try await driver.call("prepare_target", ["pid": .int(Int(appPID)), "window_id": .int(windowID), "screen_x": .number(300), "screen_y": .number(300)])
    let data = try #require(reply["structuredContent"])
    #expect(reply["isError"] == .bool(false) && data["clear"] == .bool(false) && data["stops_act"] == .bool(false))
    #expect(data["blockers"]?.array?.first?["kind"] == .string("occluded") && data["blockers"]?.array?.first?["window_id"] == .int(20))
    let missing = try await driver.call("prepare_target", [:])
    #expect(missing["structuredContent"]?["code"]?.string == "invalid_argument")
}
