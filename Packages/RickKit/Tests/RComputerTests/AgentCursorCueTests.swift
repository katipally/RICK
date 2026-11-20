import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

private let pid: pid_t = 91
private let windowID = 5

// MARK: Tree budget shares

private func buttons(_ count: Int, prefix: String) -> [FakeComputerElement] {
    (0..<count).map { FakeComputerElement("AXButton", "\(prefix)\($0)", actions: ["AXPress"]) }
}

@Test func aDeepSidebarLeavesTheComposerItsShareOfTheBudget() {
    let sidebar = FakeComputerElement("AXGroup", "", buttons(100, prefix: "chat"))
    let composer = FakeComputerElement("AXGroup", "", [FakeComputerElement("AXTextArea", "Message", actions: ["AXPress"])])
    let app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: windowID, [sidebar, composer])])
    var options = TreeOptions()
    options.maxElements = 30
    let walk = TreeWalker.walk(application: app, window: windowID, options: options)
    #expect(walk.nodes.contains { $0.title == "Message" }, "the late sibling is reached")
    #expect(walk.visited <= 30 && walk.stop == .nodeBudget && walk.note?.contains("PARTIAL TREE") == true)
    #expect(walk.nodes.filter { $0.title.hasPrefix("chat") }.count < 29, "the first subtree did not take the whole budget")
}

@Test func aRoomyTreeIsWalkedInFullAndAListKeepsItsFirstRows() {
    let small = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: windowID, [FakeComputerElement("AXGroup", "", buttons(5, prefix: "a")), FakeComputerElement("AXGroup", "", buttons(5, prefix: "b"))])])
    let all = TreeWalker.walk(application: small, window: windowID, options: TreeOptions())
    #expect(all.stop == nil && all.note == nil && all.addressable.count == 10)

    let list = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: windowID, buttons(40, prefix: "row"))])
    var options = TreeOptions()
    options.maxElements = 6
    #expect(TreeWalker.walk(application: list, window: windowID, options: options).addressable.map(\.title) == ["row0", "row1", "row2", "row3", "row4"])
}

@Test func siblingSharesAddUpToWhatIsHeldAndNeverExceedTheBudget() {
    var budget = TreeBudget(maxElements: 250, timeoutMillis: 1000)
    let first = budget.admit()
    #expect(first)
    let shares = budget.reserve(children: 5)
    #expect((0..<5).map(shares.of).reduce(0, +) == shares.held && budget.held == shares.held && shares.held <= 124)
    let oversized = budget.reserve(children: SiblingShares.maxChildren + 1)
    #expect(oversized.held == 0, "a list keeps depth-first order")
    for position in 0..<5 { budget.release(shares.of(position)) }
    #expect(budget.held == 0)
    var tight = TreeBudget(maxElements: 3, timeoutMillis: 1000)
    _ = tight.admit()
    let held = tight.reserve(children: 4).held
    #expect(held <= 1)
    let free = tight.admit()
    #expect(free, "one node is free of the hold")
    let last = tight.admit()
    #expect(!last && tight.stop == nil, "the last node is held for a later sibling, which is not a limit")
    tight.finish()
    #expect(tight.stop == .nodeBudget, "a refusal for held shares still reports a partial tree")
}

// MARK: Reveal scroll

private struct ScrollRecorder: RickComputerInput {
    let requests: LockedBox<[[String: JSONValue]]>
    let onScroll: @Sendable () -> Void
    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue {
        requests.set(requests.value + [request.arguments.values])
        onScroll()
        return ComputerReply.action("sent", effect: "unverifiable", route: "cgevent")
    }
}

private struct RevealRig {
    let driver: RickComputerDriver
    let scrolls = LockedBox<[[String: JSONValue]]>([])
    let target: FakeComputerElement

    /// A button at `frame` in a scroll area that shows (0, 0, 300, 200) of a 400 x 300 window. `onScroll` runs for each wheel scroll sent.
    init(frame: CGRect, actions: [String] = ["AXPress"], onScroll: @escaping @Sendable (FakeComputerElement) -> Void = { _ in }) {
        let button = FakeComputerElement("AXButton", "Far", actions: actions, frame: frame)
        let area = FakeComputerElement("AXScrollArea", "", frame: CGRect(x: 0, y: 0, width: 300, height: 200), [button])
        let window = FakeComputerElement("AXWindow", "Main", window: windowID, [area])
        area.setAttribute(kAXRoleAttribute, kAXScrollAreaRole as String)
        button.setRelated(kAXParentAttribute, area)
        let app = FakeComputerElement("AXApplication", "", [window])
        var host = ComputerHost()
        host.windows = { [WindowRecord(windowID: windowID, pid: pid, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 400, height: 300), layer: 0, zIndex: 1, isOnScreen: true)] }
        target = button
        driver = RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: ScrollRecorder(requests: scrolls, onScroll: { onScroll(button) }), host: host)
    }

    func revealed() async throws -> ComputerInputRequest {
        let read = try await driver.call("get_window_state", ["pid": .number(Double(pid)), "window_id": .number(Double(windowID)), "session": .string("s"), "include_screenshot": .bool(false)])
        let snapshot = try #require(read["structuredContent"]?["snapshot_id"]?.string)
        let args = ComputerArguments(["pid": .number(Double(pid)), "session": .string("s"), "element_token": .string("\(snapshot):0")])
        return try await driver.revealed(try await driver.request("click", args))
    }
}

@Test func aFrameBelowTheScrollAreaIsScrolledTowardItAtTheAreasCenter() async throws {
    let rig = RevealRig(frame: CGRect(x: 10, y: 900, width: 80, height: 20)) { $0.edit { $0.frame = CGRect(x: 10, y: 100, width: 80, height: 20) } }
    let call = try await rig.revealed()
    let sent = rig.scrolls.value
    #expect(sent.count == 1 && sent[0]["direction"]?.string == "down" && sent[0]["screen_x"] == .number(150) && sent[0]["screen_y"] == .number(100))
    #expect(call.target?.resolved?.frame == CGRect(x: 10, y: 100, width: 80, height: 20), "the call carries the frame read after the scroll")
}

@Test func revealScrollStopsAtItsAttemptLimitAndWhenNothingMoves() async throws {
    let creeping = RevealRig(frame: CGRect(x: 10, y: 5_000, width: 80, height: 20), onScroll: { target in target.edit { $0.frame = $0.frame?.offsetBy(dx: 0, dy: -60) } })
    _ = try await creeping.revealed()
    #expect(creeping.scrolls.value.count == RevealScroll.maxAttempts)

    let stuck = RevealRig(frame: CGRect(x: 10, y: 900, width: 80, height: 20), actions: ["AXPress", "AXScrollToVisible"])
    let call = try await stuck.revealed()
    #expect(stuck.target.performed == ["AXScrollToVisible"] && stuck.scrolls.value.count == 1, "one accessibility try, one wheel, then it gives up")
    #expect(call.target?.resolved?.frame == CGRect(x: 10, y: 900, width: 80, height: 20))
}

@Test func anElementAlreadyInViewIsNeverScrolled() async throws {
    let rig = RevealRig(frame: CGRect(x: 10, y: 50, width: 80, height: 20), actions: ["AXPress", "AXScrollToVisible"])
    _ = try await rig.revealed()
    #expect(rig.scrolls.value.isEmpty && rig.target.performed.isEmpty)
}

@Test func theWheelForAFrameFollowsTheAxisItIsFurthestOffAndIsBounded() {
    let area = CGRect(x: 0, y: 0, width: 300, height: 200)
    #expect(RevealScroll.wheel(for: CGRect(x: 10, y: 900, width: 20, height: 20), in: area)?.direction == .down)
    #expect(RevealScroll.wheel(for: CGRect(x: 10, y: -700, width: 20, height: 20), in: area)?.direction == .up)
    #expect(RevealScroll.wheel(for: CGRect(x: 2_000, y: 50, width: 20, height: 20), in: area)?.direction == .right)
    #expect(RevealScroll.wheel(for: CGRect(x: 100, y: 50, width: 20, height: 20), in: area) == nil)
    #expect(RevealScroll.wheel(for: CGRect(x: 10, y: 1_000_000, width: 20, height: 20), in: area)?.notches == RevealScroll.maxNotches)
    #expect(RevealScroll.direction(from: CGRect(x: 0, y: 900, width: 1, height: 1), to: CGRect(x: 0, y: 100, width: 1, height: 1)) == .down)
}

// MARK: Capture exclusion

@Test func theOverlayAndEveryWindowOfRickAreLeftOutOfRicksOwnDisplayCaptures() {
    let own = pid_t(500)
    let apps: [(pid: pid_t, bundleID: String, name: String)] = [(own, "com.rick.app", "Rick"), (600, "com.apple.Notes", "Notes"), (700, "com.1password.1password", "1Password"), (800, "com.apple.finder", "Finder")]
    let windows: [(pid: pid_t, bundleID: String, title: String?)] = [(own, "com.rick.app", nil), (800, "com.apple.systempreferences", "Privacy & Security")]
    let hidden = SensitiveApps.hiddenPIDs(apps: apps, windows: windows, ownPID: own)
    #expect(hidden.contains(own), "the agent cursor is a window of this process")
    #expect(hidden.contains(700) && hidden.contains(800) && !hidden.contains(600))
    #expect(SensitiveApps.hiddenPIDs(apps: [], windows: [], ownPID: own) == [own], "Rick is excluded even when the list does not name it")
}

// MARK: Cursor cues

@Test func keyChipsWriteModifiersInMenuOrderAndNameSpecialKeys() {
    #expect(KeyChipLabel.label(["cmd", "l"]) == "⌘L")
    #expect(KeyChipLabel.label(["shift", "cmd", "t"]) == "⇧⌘T")
    #expect(KeyChipLabel.label(["ctrl", "alt", "cmd", "Delete"]) == "⌃⌥⌘⌫")
    #expect(KeyChipLabel.label(key: "return", modifiers: []) == "↩")
    #expect(KeyChipLabel.label(key: "Page_Down", modifiers: []) == "PgDn")
    #expect(KeyChipLabel.label(key: "f5", modifiers: ["fn"]) == "fnF5")
}

@Test func theChipShowsTypingFirstThenKeysThenRickOnlyOverTheRealPointer() {
    #expect(CursorChip.shown(realInput: true, typing: true, keys: "⌘L") == .typing)
    #expect(CursorChip.shown(realInput: true, typing: false, keys: "⌘L") == .keys("⌘L"))
    #expect(CursorChip.shown(realInput: true, typing: false) == .rick)
    #expect(CursorChip.shown(realInput: false, typing: false) == nil)
}

@Test func theMenuBarWindowIsTheLayerTwentyFourWindowUnderThePoint() {
    func record(_ id: Int, layer: Int, _ bounds: CGRect, alpha: Double = 1) -> WindowRecord {
        WindowRecord(windowID: id, pid: 1, appName: "", title: "", bounds: bounds, layer: layer, zIndex: id, isOnScreen: true, alpha: alpha)
    }
    let windows = [record(1, layer: 0, CGRect(x: 0, y: 0, width: 800, height: 600)), record(2, layer: 24, CGRect(x: 0, y: 0, width: 800, height: 24)),
                   record(3, layer: 24, CGRect(x: 800, y: 0, width: 800, height: 24)), record(4, layer: 24, CGRect(x: 0, y: 0, width: 800, height: 24), alpha: 0)]
    #expect(MenuBarWindow.id(at: CGPoint(x: 100, y: 10), in: windows) == 2)
    #expect(MenuBarWindow.id(at: CGPoint(x: 900, y: 10), in: windows) == 3)
    #expect(MenuBarWindow.id(at: CGPoint(x: 100, y: 300), in: windows) == nil)
}

@Test @MainActor func theViewTakesAKeyChipAndAScrollBadgeWithoutResizingTheSurface() {
    let view = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.surface.size))
    for effects in [CursorEffects.policy(reduceMotion: false), .policy(reduceMotion: true)] {
        for label in ["⌘L", String(repeating: "W", count: 60)] { view.setChip(.keys(label), effects: effects) }
        view.setChip(.rick, effects: effects)
        view.setChip(nil, effects: effects)
        for direction in [CursorCue.Direction.up, .down, .left, .right] { view.showScroll(direction, effects: effects) }
    }
    #expect(view.frame.size == AgentCursorView.surface.size)
}

@Test @MainActor func theOverlayShowsCuesAndHideClearsThem() {
    let overlay = DesktopOverlay(status: ComputerUseStatus())
    overlay.show(app: "Safari")
    overlay.show(.keys("⌘L"), at: CGPoint(x: 10, y: 10))
    overlay.show(.scroll(.up))
    overlay.hide()
    overlay.show(.keys("⌘L"))
}
