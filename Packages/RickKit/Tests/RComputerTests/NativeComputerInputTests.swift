import ApplicationServices
import CoreGraphics
import Foundation
import os
import Testing
@testable import RChat
@testable import RComputer
@testable import RHome

struct FakeWindows: ComputerWindows {
    var frames: [Int: ComputerWindowFrame] = [:]
    var top: (window: Int, pid: pid_t)?
    var menus: Set<Int> = []
    var chromeWindows: [(window: Int, bounds: CGRect)] = []
    func chrome(of window: Int) -> [(window: Int, bounds: CGRect)] { chromeWindows }
    func menuWindows(of pid: pid_t) -> Set<Int> { menus }
    func frame(of window: Int) -> ComputerWindowFrame? { frames[window] }
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? { top }
}

/// The user's pointer and front app, recorded instead of touched.
final class FakeRealHost: RealPointerHost, @unchecked Sendable {
    struct Posted: Equatable { var type: CGEventType; var location: CGPoint; var clickState: Int64; var keyCode: Int64 = 0; var flags: UInt64 = 0; var tag: Int64 = 0; var text = "" }
    private let lock = OSAllocatedUnfairLock(initialState: (posted: [Posted](), forwarded: [pid_t](), at: CGPoint(x: 900, y: 900), frontChecks: 0))
    var refuseFront = false
    var losesFront = false
    /// Apps that are not in front, whichever the target is.
    var background: Set<pid_t> = []
    private let steps = OSAllocatedUnfairLock(initialState: [String]())
    /// `forward` and `post`, in the order the host was asked.
    var order: [String] { steps.withLock { $0 } }
    /// The front is lost once this many key-downs have been posted, whatever the pace.
    var losesFrontAfterKeyDowns: Int?
    /// The displays, when set: the pointer stops at their edge, as the system's does, and the poster is told where that is.
    var screen: CGRect?
    var posted: [Posted] { lock.withLock { $0.posted } }
    func onScreen(_ point: CGPoint) -> CGPoint {
        guard let screen else { return point }
        return CGPoint(x: min(max(point.x, screen.minX), screen.maxX - 1), y: min(max(point.y, screen.minY), screen.maxY - 1))
    }
    var forwarded: [pid_t] { lock.withLock { $0.forwarded } }
    /// A real pointer follows the events it is sent.
    func post(_ event: CGEvent) {
        steps.withLock { $0.append("post") }
        var units = [UniChar](repeating: 0, count: 4), length = 0
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &units)
        let entry = Posted(type: event.type, location: event.location, clickState: event.getIntegerValueField(.mouseEventClickState), keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                           flags: event.flags.rawValue, tag: event.getIntegerValueField(.eventSourceUserData), text: String(utf16CodeUnits: units, count: length))
        lock.withLock {
            $0.posted.append(entry)
            if entry.type != .keyDown && entry.type != .keyUp && entry.type != .flagsChanged { $0.at = onScreen(entry.location) }
        }
    }
    var location: CGPoint { lock.withLock { $0.at } }
    func setLocation(_ point: CGPoint) { lock.withLock { $0.at = point } }
    func bringForward(pid: pid_t, window: Int?) async -> Bool {
        steps.withLock { $0.append("forward") }
        lock.withLock { $0.forwarded.append(pid) }
        return !refuseFront
    }
    func isFrontmost(pid: pid_t) async -> Bool {
        lock.withLock { $0.frontChecks += 1 }
        return !losesFront && !background.contains(pid) && !(losesFrontAfterKeyDowns.map { limit in posted.filter { $0.type == .keyDown }.count >= limit } ?? false)
    }
    var frontChecks: Int { lock.withLock { $0.frontChecks } }
}

/// Stands in for the user's keyboard and mouse: `trips` is asked at every check and says whether the user has just taken over.
final class FakeMonitor: UserInputMonitor, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (started: 0, stopped: 0))
    var trips: @Sendable () -> Bool = { false }
    var counts: (started: Int, stopped: Int) { lock.withLock { $0 } }

    private struct Watch: UserInputWatch {
        let monitor: FakeMonitor
        var tookOver: Bool { monitor.trips() }
        func stop() { monitor.lock.withLock { $0.stopped += 1 } }
    }

    func start() -> any UserInputWatch {
        lock.withLock { $0.started += 1 }
        return Watch(monitor: self)
    }
}

struct FixedLayouts: KeyboardLayoutProvider {
    var map: KeyboardKeymap? = USLayout.keymap
    func keymap(ascii: Bool) async -> KeyboardKeymap? { map }
}

/// A US keyboard as a layout translation, from the fixed key codes, so tests never depend on the layout of the machine running them.
enum USLayout {
    static let base = Array("abcdefghijklmnopqrstuvwxyz0123456789=-][';\\,./`")
    static let shifted: [Character: Character] = ["1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")", "=": "+", "-": "_",
                                                  "]": "}", "[": "{", "'": "\"", ";": ":", "\\": "|", ",": "<", ".": ">", "/": "?", "`": "~"]
    static let codes: [CGKeyCode: Character] = {
        var codes: [CGKeyCode: Character] = [49: " "]
        for character in base { if let code = ComputerKeys.code(for: String(character)) { codes[code] = character } }
        return codes
    }()
    static func translate(_ code: CGKeyCode, _ shift: Bool, _ option: Bool) -> String? {
        guard !option, let character = codes[code] else { return nil }
        guard shift else { return String(character) }
        return String(shifted[character] ?? Character(character.uppercased()))
    }
    static let keymap = KeyboardKeymap(translate: translate)
    /// What a key code types with or without Shift, for replaying a typing plan into text.
    static func character(_ code: CGKeyCode, shift: Bool) -> Character? { translate(code, shift, false)?.first }
}

final class RecordingCursor: ComputerCursor, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    var log: [String] { lock.withLock { $0 } }
    func show(_ action: CursorAction, at point: CGPoint?) async { lock.withLock { $0.append("show \(action) \(point.map { "\(Int($0.x)),\(Int($0.y))" } ?? "-")") } }
}

/// A pasteboard held in memory, with the change count the real one keeps.
final class FakeClipboard: ClipboardHost, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (items: [[String: Data]](), count: 0, writes: 0))
    init(_ items: [[String: Data]] = []) { lock.withLock { $0.items = items } }
    var changeCount: Int { lock.withLock { $0.count } }
    var items: [[String: Data]] { lock.withLock { $0.items } }
    /// Writes since the start, which a paste makes two of: the text and the restore.
    var writes: Int { lock.withLock { $0.writes } }
    /// Set to make the pasteboard unreadable in whole, as one holding a file promise is.
    var unreadable = false
    func contents() -> [[String: Data]]? { unreadable ? nil : items }
    func write(_ items: [[String: Data]]) -> Int {
        lock.withLock { $0.items = items; $0.count += 1; $0.writes += 1; return $0.count }
    }
}

/// The menu an app has open, when one is.
final class RecordingMenus: OpenMenuFinding, @unchecked Sendable {
    var open: FakeComputerElement?
    func openMenu(pid: pid_t) async -> (any ComputerElement)? { open }
}

private let pid: pid_t = 777
private let window = 42
private let windowBounds = CGRect(x: 100, y: 200, width: 400, height: 300)

private struct Rig {
    let cursor = RecordingCursor()
    let host = FakeRealHost()
    let monitor = FakeMonitor()
    var windows = FakeWindows(frames: [window: ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: true)])
    var realPointer = true
    var menus = RecordingMenus()

    var input: NativeComputerInput { make() }

    func make(takeover: (any UserInputMonitor)? = nil, layouts: FixedLayouts = FixedLayouts(), pause: @escaping @Sendable (Duration) async throws -> Void = { _ in }) -> NativeComputerInput {
        let allowed = realPointer
        return NativeComputerInput(windows: windows, cursor: cursor, real: host, realPointer: { allowed }, layouts: layouts, takeover: takeover ?? monitor, menus: menus, pause: pause)
    }

    /// A screenshot twice the size of the window, as a Retina capture is.
    static let capture = ComputerCapture(id: "c1", pid: pid, windowID: window, bounds: windowBounds, pixelSize: CGSize(width: 800, height: 600))

    static func request(_ tool: String, _ arguments: [String: JSONValue], capture: ComputerCapture? = Rig.capture, windowID: Int? = window) -> ComputerInputRequest {
        ComputerInputRequest(tool: tool, arguments: ComputerArguments(arguments), session: "s",
                             target: ComputerInputTarget(pid: pid, windowID: windowID, resolved: nil, capture: capture))
    }

    func type(_ text: String, extra: [String: JSONValue] = [:]) async throws -> JSONValue {
        try await input.typeText(Rig.request("type_text", ["text": .string(text)].merging(extra) { $1 }))
    }
}

private func code(_ reply: JSONValue) -> String? { reply["structuredContent"]?["code"]?.string }
private func reason(_ reply: JSONValue) -> String? { reply["structuredContent"]?["reason"]?.string }
private func isError(_ reply: JSONValue) -> Bool { reply["isError"] == .bool(true) }
private let clickArgs: [String: JSONValue] = ["x": .number(200), "y": .number(100), "capture_id": .string("c1")]

// MARK: Keys

@Test func aCommandChordHoldsItsModifierAroundTheKeyOnTheHIDTap() async throws {
    let rig = Rig()
    let reply = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("l"), "modifiers": .array([.string("cmd")])]))
    #expect(!isError(reply) && reply["structuredContent"]?["effect"]?.string == "unverifiable" && reply["structuredContent"]?["route"]?.string == "cgevent" && reply["structuredContent"]?["event_route"]?.string == "hid_tap")
    let posted = rig.host.posted
    #expect(posted.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged] && posted.map(\.keyCode) == [55, 37, 37, 55])
    #expect(posted[1].flags & CGEventFlags.maskCommand.rawValue != 0 && posted[3].flags & CGEventFlags.maskCommand.rawValue == 0)
    #expect(posted.allSatisfy { $0.tag == RickInputTag.value } && rig.host.forwarded == [pid])
}

@Test func hotkeyHoldsEveryModifierAndPressesTheLastKey() async throws {
    let rig = Rig()
    _ = try await rig.input.hotkey(Rig.request("hotkey", ["keys": .array([.string("cmd"), .string("shift"), .string("t")])]))
    let pressed = rig.host.posted.filter { $0.type == .keyDown || $0.type == .keyUp }
    #expect(pressed.map(\.keyCode) == [17, 17])
    #expect(pressed[0].flags & CGEventFlags.maskShift.rawValue != 0 && pressed[0].flags & CGEventFlags.maskCommand.rawValue != 0)
}

@Test func aKeyForAWindowThatIsNotOnScreenIsRefusedBeforeAnythingIsPosted() async throws {
    var rig = Rig()
    rig.windows.frames[window] = ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: false)
    let away = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("escape")]))
    #expect(code(away) == "background_unavailable" && reason(away) == "window_not_on_screen" && rig.host.posted.isEmpty)
}

@Test func escapeAndReturnGoToAnOpenMenuThroughAccessibilityAndPostNoKeys() async throws {
    var rig = Rig()
    let menu = FakeComputerElement("AXMenu")
    let item = FakeComputerElement("AXMenuItem", "Copy")
    menu.setList(kAXSelectedChildrenAttribute, [item])
    let menus = RecordingMenus()
    menus.open = menu
    rig.menus = menus
    let escape = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("escape")]))
    #expect(!isError(escape) && escape["structuredContent"]?["route"]?.string == "ax_menu" && menu.performed == ["AXCancel"], "\(escape)")
    let enter = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("return")]))
    #expect(!isError(enter) && item.performed == ["AXPress"])
    #expect(rig.host.posted.isEmpty)
}

@Test func anArrowForAnOpenMenuIsPostedAndEscapeFallsBackToKeysWhenTheMenuCannotBeCancelled() async throws {
    var rig = Rig()
    rig.windows.menus = [77]
    let down = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("down")]))
    #expect(!isError(down) && rig.host.posted.map(\.keyCode) == [125, 125], "\(down)")
    var stuck = Rig()
    let menu = FakeComputerElement("AXMenu")
    menu.setPerformResult(.unsupported)
    let menus = RecordingMenus()
    menus.open = menu
    stuck.menus = menus
    let escape = try await stuck.input.pressKey(Rig.request("press_key", ["key": .string("escape")]))
    #expect(!isError(escape) && stuck.host.posted.map(\.keyCode) == [53, 53], "\(escape)")
}

@Test func onlyEscapeReturnAndTheArrowsAreAMenusKeys() async throws {
    var rig = Rig()
    rig.windows.menus = [77]
    rig.windows.frames[window] = ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: false)
    let chord = try await rig.input.hotkey(Rig.request("hotkey", ["keys": .array([.string("cmd"), .string("n")])]))
    let letter = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("a")]))
    #expect(code(chord) == "background_unavailable" && code(letter) == "background_unavailable" && rig.host.posted.isEmpty, "any other key still needs its window live")
}

@Test func anOpenMenuIsAnAXMenuOutsideTheMenuBarAndTheBarsOwnMenusAreNotOpen() async {
    let bar = FakeComputerElement("AXMenuBar", "", [FakeComputerElement("AXMenuBarItem", "File", [FakeComputerElement("AXMenu")])])
    let closed = FakeComputerElement("AXApplication", "", [bar, FakeComputerElement("AXWindow", "Doc", [FakeComputerElement("AXGroup")])])
    #expect(await AXOpenMenu(ax: FakeComputerAX(apps: [9: closed])).openMenu(pid: 9) == nil)
    let context = FakeComputerElement("AXMenu")
    for open in [FakeComputerElement("AXApplication", "", [bar, FakeComputerElement("AXWindow", "Doc", [context])]), FakeComputerElement("AXApplication", "", [bar, context])] {
        let found = await AXOpenMenu(ax: FakeComputerAX(apps: [9: open])).openMenu(pid: 9)
        #expect(found?.isSame(as: context) == true)
    }
}

@Test func returnCarriesItsCharacterOnBothEventsAndOtherKeysCarryNone() async throws {
    let rig = Rig()
    _ = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("return")]))
    _ = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("tab")]))
    let posted = rig.host.posted
    #expect(posted.map(\.keyCode) == [36, 36, 48, 48] && posted.map(\.text) == ["\r", "\r", "", ""])
    #expect(posted.allSatisfy { $0.flags & CGEventFlags.maskCommand.rawValue == 0 })
}

@Test func anUnknownKeyIsRefusedAndTheSettingOffRefusesEveryGestureBeforeAnythingIsPosted() async throws {
    let rig = Rig()
    let unknown = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("cmd+shift+t")]))
    #expect(code(unknown) == "invalid_argument" && (unknown["structuredContent"]?["hint"]?.string ?? "").contains("hotkey"))
    var off = Rig()
    off.realPointer = false
    let key = try await off.input.pressKey(Rig.request("press_key", ["key": .string("a")]))
    let click = try await off.input.click(Rig.request("click", clickArgs))
    let typed = try await off.input.typeText(Rig.request("type_text", ["text": .string("a")]))
    for reply in [key, click, typed] { #expect(code(reply) == "foreground_unavailable" && reason(reply) == "real_pointer_disabled") }
    #expect(off.host.posted.isEmpty && off.host.forwarded.isEmpty)
}

@Test func aKeyChordShowsItsChipOnTheCursor() async throws {
    let rig = Rig()
    _ = try await rig.input.hotkey(Rig.request("hotkey", ["keys": .array([.string("cmd"), .string("shift"), .string("t")])]))
    _ = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("return")]))
    #expect(rig.cursor.log.contains("show keys(\"⇧⌘T\") -") && rig.cursor.log.contains("show keys(\"↩\") -"))
}

// MARK: Typing

@Test func typingPostsChunkedUnicodeEventsThroughTheHIDTap() async throws {
    let rig = Rig()
    let reply = try await rig.type("Abcdefghi")
    #expect(!isError(reply))
    let posted = rig.host.posted
    #expect(posted.allSatisfy { $0.tag == RickInputTag.value })
    #expect(posted.filter { $0.type == .keyDown }.count == 3, "nine characters go out as Unicode payloads, four to an event")
    #expect(posted.filter { $0.type == .flagsChanged }.isEmpty && posted.filter { $0.type == .keyUp }.count == 3, "no modifier is pressed for text")
    #expect(rig.monitor.counts.started == 1 && rig.host.forwarded == [pid])
}

@Test func digitsAndSignsAreTypedOneToAKeyWithShiftPressedSoNoAppSeesAFourCharacterPayload() async throws {
    let rig = Rig()
    let reply = try await rig.type("64.5*18/100=")
    #expect(!isError(reply) && reply["structuredContent"]?["delivered_chars"] == .number(12))
    let posted = rig.host.posted
    let downs = posted.filter { $0.type == .keyDown }
    #expect(downs.map(\.keyCode) == [22, 21, 47, 23, 28, 18, 28, 44, 18, 29, 29, 24], "the point is the period key, not a payload: \(downs.map(\.keyCode))")
    #expect(downs.allSatisfy { $0.text.isEmpty }, "no key carries a payload")
    #expect(posted.filter { $0.type == .flagsChanged }.map(\.keyCode) == [56, 56], "Shift goes down and up around the asterisk only")
    #expect(downs.map { $0.flags & CGEventFlags.maskShift.rawValue != 0 } == (0..<12).map { $0 == 4 })
    #expect(posted.filter { $0.type == .keyDown }.count == posted.filter { $0.type == .keyUp }.count)
}

@Test func lettersStillTravelInPayloadsAndAnythingElseBreaksTheRun() {
    let keys = "ab 12 cd".map { BurstTyping.resolve($0, keymap: USLayout.keymap) }
    let downs = BurstTyping.plan(keys).filter { $0.down && !$0.isModifier }
    #expect(downs.map(\.text) == ["ab ", nil, nil, " cd"] && downs.map(\.code) == [0, 18, 19, 0])
    #expect(BurstTyping.resolve("é", keymap: USLayout.keymap).text == "é" && BurstTyping.resolve(".", keymap: nil).text == ".")
    let unmapped = "1.5".map { BurstTyping.resolve($0, keymap: nil) }
    #expect(BurstTyping.plan(unmapped).filter(\.down).allSatisfy { $0.span == 1 }, "a digit or point with no key is a payload of its own")
}

@Test func theSpaceThatEndsALinesMarkerIsAKeyOfItsOwnSoABlockEditorSeesTheShortcut() {
    func downs(_ text: String) -> [(text: String?, code: CGKeyCode, span: Int)] {
        BurstTyping.plan(BurstTyping.resolve(text, keymap: USLayout.keymap)).filter { $0.down && !$0.isModifier }.map { ($0.text, $0.code, $0.span) }
    }
    let heading = downs("# Title here")
    #expect(heading.map { $0.text } == [nil, nil, "Titl", "e he", "re"] && heading[1].code == 49, "the space after # is the Space key: \(heading)")
    for marker in ["- item", "[] todo", "1. first", "> quote", "* point", "\n# Second", "Line\n- item", "```swift"] {
        let keys = BurstTyping.resolve(marker, keymap: USLayout.keymap)
        let space = keys.first { $0.character == " " }
        #expect(marker.contains(" ") == false || space?.text == nil, "\(marker): the space after a marker is a real key")
    }
    let prose = BurstTyping.resolve("Hello, big world - fine 1. ok", keymap: USLayout.keymap)
    #expect(prose.filter { $0.character == " " }.allSatisfy { $0.text == " " }, "a space after a letter is never a key of its own, and only the first space of a line can end a marker")
    #expect(BurstTyping.resolve("  # x", keymap: USLayout.keymap).filter { $0.character == " " }.map { $0.text } == [" ", " ", nil], "leading spaces are not a marker, the one after it is")
    #expect(BurstTyping.resolve("# a", keymap: nil).map { $0.text } == ["#", " ", "a"], "with no layout everything is a payload")
}

@Test func returnInTypedTextCarriesItsCharacterLikeThePressedKeyDoes() async throws {
    #expect(TypedKey.resolve("\n", keymap: USLayout.keymap).text == "\r" && TypedKey.resolve("\t", keymap: USLayout.keymap).text == nil)
    let rig = Rig()
    _ = try await rig.type("# Title\nbody\n")
    let returns = rig.host.posted.filter { $0.keyCode == 36 }
    #expect(returns.count == 4 && returns.allSatisfy { $0.text == "\r" }, "both events of each Return carry the character: \(returns)")
    let human = Rig()
    _ = try await human.type("a\nb", extra: ["delay_ms": .number(0)])
    #expect(human.host.posted.filter { $0.keyCode == 36 }.allSatisfy { $0.text == "\r" } && human.host.posted.contains { $0.keyCode == 36 })
}

@Test func aMarkdownMarkerTypedIntoAnAppGoesOutAsRealKeysUpToItsSpace() async throws {
    let rig = Rig()
    _ = try await rig.type("## Plan\n- one\n[] two")
    let downs = rig.host.posted.filter { $0.type == .keyDown }
    let spaces = downs.filter { $0.keyCode == 49 }
    #expect(spaces.count == 3, "one Space key after each of ##, - and []: \(downs.map(\.keyCode))")
    #expect(spaces.allSatisfy { $0.text.isEmpty })
}

@Test func theWorstCaseBurstStillFitsTheTypingBudget() throws {
    try NativeComputerInput.checkTypingBudget(characters: NativeComputerInput.maxTypedCharacters, base: BurstTyping.perCharacter / 1.25)
}

@Test func typeTextWaitsForTheAppToReadItsKeysBeforeItReturns() async throws {
    let rig = Rig()
    let pauses = LockedBox<[Duration]>([])
    let reply = try await rig.make(pause: { pauses.set(pauses.value + [$0]) }).typeText(Rig.request("type_text", ["text": .string("hi")]))
    #expect(!isError(reply) && pauses.value.last == NativeComputerInput.deliverySettle)
}

@Test func returnInTheTextIsARealKeyAndACharacterTheLayoutLacksIsAPayload() async throws {
    let rig = Rig()
    let reply = try await rig.type("é\n")
    #expect(reply["structuredContent"]?["delivered_chars"] == .number(2))
    #expect(rig.host.posted.filter { $0.type == .keyDown }.map(\.keyCode) == [0, 36])
}

@Test func typingChecksTheAppIsStillInFrontBeforeEachChunkAndRefusesWhenItIsNot() async throws {
    let rig = Rig()
    _ = try await rig.type(String(repeating: "a", count: 30))
    #expect(rig.host.frontChecks >= 3)
    let losing = Rig()
    losing.host.losesFront = true
    let reply = try await losing.type("hello")
    #expect(code(reply) == "foreground_unavailable" && reason(reply) == "activation_lost" && losing.host.posted.isEmpty)
}

@Test func typingThatLosesTheFrontMidwayReportsHowMuchWentOutAndIsNotSafeToRetype() async throws {
    let rig = Rig()
    rig.host.losesFrontAfterKeyDowns = 2
    let reply = try await rig.type(String(repeating: "a", count: 20))
    #expect(reason(reply) == "activation_lost" && reply["structuredContent"]?["delivered_chars"] == .number(8) && reply["structuredContent"]?["requested_chars"] == .number(20))
    let line = ActionVerdict.parse(ActionReport(reply).verdict("type \"aaaa\"", next: nil))
    let summary = line?["summary"]?.string ?? ""
    #expect(summary.hasPrefix("Failed: type") && summary.contains("Partially typed 8 of 20 characters before the app lost the front") && line?["effect"] == .string("partial") && line?["error_code"] == .string("partial_input"), "\(summary)")
    #expect(!summary.contains("NOT performed"))
}

@Test func typeTextRefusesATextTooLongForItsBudgetAndNamesTheChunkSize() async throws {
    let rig = Rig()
    let reply = try await rig.type(String(repeating: "x", count: 4000), extra: ["delay_ms": .number(200)])
    #expect(code(reply) == "invalid_argument" && (reply["structuredContent"]?["max_chunk_chars"]?.integer ?? 4000) < 4000)
    #expect(rig.host.posted.isEmpty && rig.host.forwarded.isEmpty)
}

@Test func typingDrawsTheTypingMarkOnTheCursorWhetherOrNotTheTextGoesOut() async throws {
    let rig = Rig()
    _ = try await rig.type("hi")
    #expect(rig.cursor.log.contains("show typing -"))
    let losing = Rig()
    losing.host.losesFront = true
    let reply = try await losing.type("hi")
    #expect(isError(reply) && losing.cursor.log.contains("show typing -"))
}

@Test func aDeadKeyHasNoStrokeSoItsCharacterGoesOutAsAPayload() {
    // US-International: the apostrophe, quote, grave, tilde and caret keys start an accent that would fuse with the next letter.
    let international = KeyboardKeymap { code, shift, option in
        let dead: Set<CGKeyCode> = [39, 50]
        return dead.contains(code) || (shift && code == 22) ? nil : USLayout.translate(code, shift, option)
    }
    #expect(international.stroke(for: "'") == nil && international.stroke(for: "\"") == nil && international.stroke(for: "`") == nil && international.stroke(for: "~") == nil)
    #expect(international.stroke(for: "a") == KeyStroke(code: 0) && international.stroke(for: ",") != nil)
}

// MARK: Clicks

@Test func aClickEndsWithItsLastMouseUpAndNothingIsPostedAfterIt() async throws {
    let rig = Rig()
    _ = try await rig.input.click(Rig.request("click", clickArgs.merging(["count": .number(2)]) { $1 }))
    let posted = rig.host.posted
    #expect(posted.last?.type == .leftMouseUp && posted.last?.location == CGPoint(x: 200, y: 250), "the gesture ends on the press point")
    #expect(posted.suffix(4).map(\.type) == [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp] && posted.suffix(4).map(\.clickState) == [1, 1, 2, 2])
}

@Test func aPixelClickBringsTheAppForwardMovesTheRealPointerAndLeavesItThere() async throws {
    let rig = Rig()
    let input = rig.input
    let reply = try await input.click(Rig.request("click", clickArgs))
    #expect(!isError(reply) && reply["structuredContent"]?["route"]?.string == "cgevent" && reply["structuredContent"]?["event_route"]?.string == "hardware_pointer")
    #expect(rig.host.forwarded == [pid])
    let target = CGPoint(x: 200, y: 250)
    let posted = rig.host.posted
    let press = try #require(posted.firstIndex { $0.type == .leftMouseDown })
    #expect(posted[press + 1].type == .leftMouseUp && posted[press].location == target && posted[press].clickState == 1)
    #expect(posted[..<press].allSatisfy { $0.type == .mouseMoved } && posted[..<press].count > 10, "the pointer travels there in steps")
    #expect(posted[press - 1].location == target, "and arrives exactly on the aim")
    #expect(posted.last?.type == .leftMouseUp && rig.host.location == target, "nothing is handed back: the pointer stays where the gesture left it")
    #expect(posted.allSatisfy { $0.tag == RickInputTag.value }, "every event is tagged as Rick's own")
    #expect(rig.cursor.log.contains("show click \(Int(target.x)),\(Int(target.y))"), "the agent cursor is drawn where the real pointer lands")
    #expect(rig.monitor.counts.started == 1 && rig.monitor.counts.stopped == 0, "the watch outlives the gesture")
    await input.finish()
    #expect(rig.monitor.counts.stopped == 1, "and ends with the session")
}

@Test func theRealPointerNeverClicksThroughAnotherWindowOrAnAppThatLeftTheFront() async throws {
    var rig = Rig()
    rig.windows.top = (window: 9, pid: 5)
    let covered = try await rig.input.click(Rig.request("click", clickArgs))
    #expect(code(covered) == "target_occluded" && rig.host.posted.isEmpty)
    rig.windows.top = (window: 43, pid: pid)
    let sheet = try await rig.input.click(Rig.request("click", clickArgs))
    #expect(!isError(sheet) && !rig.host.posted.isEmpty, "a sheet or panel of the target's own app on top of the point is the target: \(sheet)")
    var matching = Rig()
    matching.windows.top = (window: window, pid: pid)
    let uncovered = try await matching.input.click(Rig.request("click", clickArgs))
    #expect(!isError(uncovered) && !matching.host.posted.isEmpty)
    let losing = Rig()
    losing.host.losesFront = true
    let slipped = try await losing.input.click(Rig.request("click", clickArgs))
    #expect(code(slipped) == "foreground_unavailable" && losing.host.posted.isEmpty, "the app was no longer in front when the events were due")
    let stuck = Rig()
    stuck.host.refuseFront = true
    let refused = try await stuck.input.click(Rig.request("click", clickArgs))
    #expect(code(refused) == "foreground_unavailable" && reason(refused) == "activation_refused" && stuck.host.posted.isEmpty)
}

@Test func aPointerTheUserTookAfterTheClickIsNotPulledBack() async throws {
    let rig = Rig()
    let host = rig.host
    let grabbed = rig.make(pause: { _ in if host.posted.contains(where: { $0.type == .leftMouseUp }) { host.setLocation(CGPoint(x: 5, y: 5)) } })
    _ = try await grabbed.click(Rig.request("click", clickArgs))
    #expect(host.posted.last?.type == .leftMouseUp && host.location == CGPoint(x: 5, y: 5))
}

@Test func aCancelledClickStillReleasesTheButton() async throws {
    let rig = Rig()
    let host = rig.host
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let input = rig.make(pause: { _ in
        if host.posted.contains(where: { $0.type == .leftMouseDown }), !cancelled.withLock({ let was = $0; $0 = true; return was }) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try Task.checkCancellation()
    })
    let click = Task { try await input.click(Rig.request("click", clickArgs)) }
    _ = await click.result
    let posted = host.posted
    #expect(posted.contains { $0.type == .leftMouseDown } && posted.last?.type == .leftMouseUp, "the release goes out even when the gesture is cut short")
}

@Test func aPointerTheSystemStoppedAtTheScreenEdgeIsNotTheUsersHand() async throws {
    let rig = Rig()
    let screen = CGRect(x: 0, y: 0, width: 300, height: 400)
    rig.host.screen = screen
    let reply = try await rig.input.click(Rig.request("click", ["x": .number(700), "y": .number(500)]))
    #expect(!isError(reply) && code(reply) == nil, "\(reply)")
    let mouse = rig.host.posted.filter { $0.type != .keyDown && $0.type != .keyUp && $0.type != .flagsChanged }
    #expect(mouse.contains { $0.type == .leftMouseDown } && mouse.allSatisfy { screen.contains($0.location) }, "every event lands on a display")
}

@Test func aClickOnTheMenuBarOfAnAppWithNoWindowNeedsNoWindowId() async throws {
    let rig = Rig()
    let reply = try await rig.input.click(Rig.request("click", ["screen_x": .number(40), "screen_y": .number(10)], capture: nil, windowID: nil))
    #expect(!isError(reply) && code(reply) == nil, "\(reply)")
}

@Test func aGestureRefusedBeforeItStartsPostsNothing() async throws {
    let rig = Rig()
    rig.host.losesFront = true
    let reply = try await rig.input.click(Rig.request("click", clickArgs))
    #expect(code(reply) == "foreground_unavailable" && rig.host.posted.isEmpty)
}

@Test func refusalsSpeakInTheComputerToolsWordsAndRuleOutAnotherApp() async throws {
    var rig = Rig()
    let noCapture = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], capture: nil))
    let wrongWindow = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], capture: ComputerCapture(id: "c2", pid: pid, windowID: window + 1, bounds: windowBounds, pixelSize: CGSize(width: 800, height: 600))))
    let noWindow = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], windowID: nil))
    rig.windows.frames[window] = ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: false)
    let away = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("a")]))
    for reply in [noCapture, wrongWindow, noWindow, away] {
        let words = ActionReport(reply).message
        for internalName in ["list_windows", "capture_id", "window_id"] { #expect(!words.contains(internalName), "\(internalName) in: \(words)") }
    }
    let report = ActionReport(away)
    #expect(report.message.contains("never acts on a different app") && report.code == "background_unavailable" && report.reason == "window_not_on_screen")
    #expect(ActionReport(noCapture).message.contains("look with pixels=true"))
}

@Test func aPixelCallIsRefusedWhenItsFrameCannotBeProven() async throws {
    var rig = Rig()
    let noCapture = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], capture: nil))
    #expect(code(noCapture) == "px_capture_unavailable")
    let outside = try await rig.input.click(Rig.request("click", ["x": .number(5000), "y": .number(5)]))
    #expect(code(outside) == "point_outside_window")
    rig.windows.frames[window] = ComputerWindowFrame(pid: pid, bounds: CGRect(x: 100, y: 200, width: 700, height: 300), isOnScreen: true)
    let resized = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)]))
    #expect(code(resized) == "px_frame_mismatch")
    rig.windows.frames[window] = ComputerWindowFrame(pid: 1, bounds: windowBounds, isOnScreen: true)
    let foreign = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)]))
    #expect(code(foreign) == "window_target_not_found")
    rig.windows.frames[window] = nil
    let gone = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)]))
    #expect(code(gone) == "px_window_not_found")
    #expect(rig.host.posted.isEmpty)
}

// MARK: Drag, scroll and hover

@Test func aDragReachesTheDropOnTheRealPointer() async throws {
    let rig = Rig()
    let reply = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(100), "to_y": .number(0)]))
    #expect(!isError(reply) && reply["structuredContent"]?["event_route"]?.string == "hardware_pointer")
    let posted = rig.host.posted
    let kinds = posted.map(\.type)
    let press = try #require(kinds.firstIndex(of: .leftMouseDown))
    #expect(kinds.first == .mouseMoved && kinds.filter { $0 == .leftMouseDragged }.count > 4)
    #expect(posted[press].location == CGPoint(x: 100, y: 200) && kinds[(press + 1)..<(kinds.lastIndex(of: .leftMouseUp) ?? press)].allSatisfy { $0 == .leftMouseDragged })
    #expect(posted.contains { $0.type == .leftMouseDragged && $0.location == CGPoint(x: 150, y: 200) })
    #expect(posted.last?.type == .leftMouseUp && posted.last?.location == CGPoint(x: 150, y: 200))
    #expect(rig.cursor.log.contains("show drag 100,200"))
}

@Test func leakedClosingTagsAreNotTypedOnTheKeyboard() async throws {
    let rig = Rig()
    let reply = try await rig.type("hello</text>")
    #expect(!isError(reply) && reply["structuredContent"]?["delivered_chars"] == .int(5), "\(reply)")
}

@Test func aDragMayEndOutsideTheWindowOnAScreenPointOrAWindowPixelButMustStartInsideIt() async throws {
    let rig = Rig()
    let toScreen = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(1500), "to_y": .number(40), "end_screen": .bool(true)]))
    #expect(!isError(toScreen) && rig.host.posted.last?.type == .leftMouseUp && rig.host.posted.last?.location == CGPoint(x: 1500, y: 40), "a screen point is dropped on as it is")
    let again = Rig()
    let toPixel = try await again.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(2000), "to_y": .number(0)]))
    #expect(!isError(toPixel) && again.host.posted.last?.location == CGPoint(x: 1100, y: 200), "a window pixel past the window is still mapped through the screenshot")
    let outside = Rig()
    let from = try await outside.input.drag(Rig.request("drag", ["from_x": .number(5000), "from_y": .number(0), "to_x": .number(10), "to_y": .number(10)]))
    #expect(code(from) == "point_outside_window" && outside.host.posted.isEmpty, "only the start is held to the window")
}

@Test func aPixelScrollPostsWheelEventsAndAKeyScrollPostsKeys() async throws {
    let rig = Rig()
    let wheel = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("down"), "amount": .number(2), "x": .number(200), "y": .number(100)]))
    #expect(!isError(wheel) && rig.host.posted.filter { $0.type == .scrollWheel }.count == 2)
    let keys = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("up"), "by": .string("page")], capture: nil))
    #expect(keys["structuredContent"]?["path"]?.string == "key_events")
    #expect(rig.host.posted.suffix(2).map(\.keyCode) == [116, 116])
}

@Test func aScrollAtScreenPointsNeedsNoScreenshot() async throws {
    let rig = Rig()
    let reply = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("down"), "screen_x": .number(150), "screen_y": .number(250)], capture: nil))
    #expect(!isError(reply) && rig.host.posted.contains { $0.type == .scrollWheel })
}

@Test func aScrollShowsItsDirectionBothAtAPointAndByKeys() async throws {
    let rig = Rig()
    _ = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("down"), "amount": .number(1), "x": .number(200), "y": .number(100)]))
    _ = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("left")], capture: nil))
    #expect(rig.cursor.log.filter { $0.hasPrefix("show scroll") }.count == 2)
}

@Test func moveCursorOnlyDrawsTheCursorWithoutATargetAndMovesTheRealPointerWithOne() async throws {
    let rig = Rig()
    let free = ComputerInputRequest(tool: "move_cursor", arguments: ComputerArguments(["x": .number(50), "y": .number(60)]), session: "s", target: nil)
    let moved = try await rig.input.moveCursor(free)
    #expect(!isError(moved) && rig.cursor.log == ["show hover 50,60"] && rig.host.posted.isEmpty)
    let hover = try await rig.input.moveCursor(Rig.request("move_cursor", clickArgs))
    #expect(!isError(hover) && !rig.host.posted.isEmpty && rig.host.posted.allSatisfy { $0.type == .mouseMoved })
}

@Test func everyGestureBringsTheAppToTheFrontOnceAndOnlyThenPostsRealEvents() async throws {
    let calls: [(String, [String: JSONValue])] = [
        ("click", clickArgs),
        ("scroll", ["direction": .string("down"), "x": .number(200), "y": .number(100), "capture_id": .string("c1")]),
        ("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(100), "to_y": .number(0)]),
        ("type_text", ["text": .string("hello")]),
        ("press_key", ["key": .string("a")]),
        ("move_cursor", clickArgs),
    ]
    for (tool, arguments) in calls {
        let rig = Rig()
        let request = Rig.request(tool, arguments)
        let reply: JSONValue
        switch tool {
        case "click": reply = try await rig.input.click(request)
        case "scroll": reply = try await rig.input.scroll(request)
        case "drag": reply = try await rig.input.drag(request)
        case "type_text": reply = try await rig.input.typeText(request)
        case "press_key": reply = try await rig.input.pressKey(request)
        default: reply = try await rig.input.moveCursor(request)
        }
        let order = rig.host.order
        #expect(!isError(reply) && order.first == "forward" && order.count > 1 && order.dropFirst().allSatisfy { $0 == "post" }, "\(tool): \(order.prefix(4)) \(reply)")
    }
}

// MARK: Full-screen browser chrome

/// A Chromium browser in full screen draws its tab strip and toolbar as windows of their own, above the page's window and overlapping its top edge.
private let toolbarWindow = 45526
private let toolbarBounds = CGRect(x: 100, y: 150, width: 400, height: 60)

@Test func aGestureIsNotRefusedForATabStripOrToolbarWindowOfTheSameAppThatIsOnTopOfThePoint() async throws {
    var rig = Rig()
    rig.windows.top = (window: toolbarWindow, pid: pid)
    rig.windows.chromeWindows = [(toolbarWindow, toolbarBounds)]
    let tab = FakeComputerElement("AXRadioButton", "Tokyo", frame: CGRect(x: 120, y: 160, width: 100, height: 30))
    let clicked = try await rig.input.click(elementRequest("click", tab, snapshotFrame: nil))
    #expect(!isError(clicked) && rig.host.posted.first { $0.type == .leftMouseDown }?.location == CGPoint(x: 170, y: 175), "a tab in the toolbar window is inside the target: \(clicked)")
    var dragger = Rig()
    dragger.windows.top = (window: toolbarWindow, pid: pid)
    dragger.windows.chromeWindows = [(toolbarWindow, toolbarBounds)]
    let dragged = try await dragger.input.drag(elementRequest("drag", tab, snapshotFrame: nil, ["to_x": .number(300), "to_y": .number(175), "end_screen": .bool(true)]))
    #expect(!isError(dragged) && dragger.host.posted.last?.type == .leftMouseUp && dragger.host.posted.last?.location == CGPoint(x: 300, y: 175), "\(dragged)")
}

/// A window list that is read again and again: each read of the point gives the next of `tops`, and the last one for every read after.
final class SettlingWindows: ComputerWindows, @unchecked Sendable {
    let frames: [Int: ComputerWindowFrame]
    private let reads: OSAllocatedUnfairLock<[(window: Int, pid: pid_t)?]>
    init(frames: [Int: ComputerWindowFrame], tops: [(window: Int, pid: pid_t)?]) { self.frames = frames; reads = OSAllocatedUnfairLock(initialState: tops) }
    func frame(of window: Int) -> ComputerWindowFrame? { frames[window] }
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? { reads.withLock { $0.count > 1 ? $0.removeFirst() : $0.first ?? nil } }
}

private func settling(_ rig: Rig, tops: [(window: Int, pid: pid_t)?], pauses: OSAllocatedUnfairLock<[Duration]> = OSAllocatedUnfairLock(initialState: [])) -> NativeComputerInput {
    NativeComputerInput(windows: SettlingWindows(frames: rig.windows.frames, tops: tops), cursor: rig.cursor, real: rig.host, realPointer: { true }, layouts: FixedLayouts(), takeover: rig.monitor, menus: rig.menus,
                        pause: { duration in pauses.withLock { $0.append(duration) } })
}

@Test func aWindowFoundOnTopOfTheTargetIsReadAgainAfterASettleBeforeItRefuses() async throws {
    let pauses = OSAllocatedUnfairLock(initialState: [Duration]())
    let rig = Rig()
    let left = try await settling(rig, tops: [(window: 9, pid: 5), nil], pauses: pauses).click(Rig.request("click", clickArgs))
    #expect(!isError(left) && !rig.host.posted.isEmpty, "a window that was only on its way in is no blocker: \(left)")
    #expect(pauses.withLock { $0.contains(NativeComputerInput.occlusionSettle) }, "the list is read again after the settle")
    #expect(rig.host.forwarded == [pid], "and the app was not raised for it")
    let swapped = Rig()
    let replaced = try await settling(swapped, tops: [(window: 9, pid: 5), (window: window, pid: pid)]).click(Rig.request("click", clickArgs))
    #expect(!isError(replaced) && !swapped.host.posted.isEmpty, "the target is on top once the list has caught up")
    let stuck = Rig()
    let covered = try await settling(stuck, tops: [(window: 9, pid: 5)]).click(Rig.request("click", clickArgs))
    #expect(code(covered) == "target_occluded" && stuck.host.posted.isEmpty && stuck.host.forwarded == [pid], "a blocker that stays is refused without raising anything: \(covered)")
}

@Test func aBlockerFromAnAppThatIsNotInFrontIsRaisedPastOnceAndThenRefusedIfItStays() async throws {
    let lifted = Rig()
    lifted.host.background = [5]
    let sent = try await settling(lifted, tops: [(window: 9, pid: 5), (window: 9, pid: 5), nil]).click(Rig.request("click", clickArgs))
    #expect(!isError(sent) && !lifted.host.posted.isEmpty && lifted.host.forwarded == [pid, pid], "the target is raised once past the background window: \(sent)")
    let stays = Rig()
    stays.host.background = [5]
    let covered = try await settling(stays, tops: [(window: 9, pid: 5)]).click(Rig.request("click", clickArgs))
    #expect(code(covered) == "target_occluded" && stays.host.posted.isEmpty && stays.host.forwarded == [pid, pid], "one retry, then the refusal: \(covered)")
}

@Test func aWindowThatHostsASheetHoldsTheFocusWhileTheSheetIsKey() {
    let sheet = FakeComputerElement("AXSheet", window: 77)
    let target = FakeComputerElement("AXWindow", window: 42)
    target.setList("AXSheets", [sheet])
    let other = FakeComputerElement("AXWindow", window: 50)
    func app(focus: FakeComputerElement?, _ windows: [FakeComputerElement]) -> FakeComputerElement {
        let app = FakeComputerElement("AXApplication")
        app.setList("AXWindows", windows)
        if let focus { app.setRelated(kAXFocusedWindowAttribute, focus) }
        return app
    }
    func holds(_ id: Int, _ app: FakeComputerElement) -> Bool { SystemRealPointerHost.holdsFocus(id, in: app) }
    #expect(holds(42, app(focus: target, [target, other])), "the window itself is key")
    #expect(holds(42, app(focus: sheet, [target, other])), "its sheet is key")
    #expect(holds(42, app(focus: nil, [target, other])), "no focused window is reported while the sheet is key")
    #expect(!holds(50, app(focus: nil, [target, other])), "a window with no sheet is not held by an app with no focus")
    #expect(!holds(50, app(focus: sheet, [target, other])), "another window's sheet is not this window's focus")
    #expect(!holds(42, app(focus: other, [target, other])), "another window of the app is key")
    #expect(!holds(42, app(focus: nil, [other])), "the window is not the app's")
    let child = FakeComputerElement("AXSheet", window: 88)
    let parent = FakeComputerElement("AXWindow", window: 44, [child])
    #expect(holds(44, app(focus: child, [parent])), "a child of the window that is key")
}

@Test func aWindowOfAnotherAppStillBlocksItsPointAndPointsOutsideEveryPartAreRefused() async throws {
    var rig = Rig()
    rig.windows.top = (window: 43, pid: pid)
    rig.windows.chromeWindows = [(toolbarWindow, toolbarBounds)]
    let tab = FakeComputerElement("AXRadioButton", "Tokyo", frame: CGRect(x: 120, y: 160, width: 100, height: 30))
    let own = try await rig.input.click(elementRequest("click", tab, snapshotFrame: nil))
    #expect(!isError(own) && !rig.host.posted.isEmpty, "another window of the app is the app's own")
    var other = Rig()
    other.windows.top = (window: toolbarWindow, pid: 5)
    other.windows.chromeWindows = [(toolbarWindow, toolbarBounds)]
    let foreign = try await other.input.click(elementRequest("click", tab, snapshotFrame: nil))
    #expect(code(foreign) == "target_occluded" && other.host.posted.isEmpty, "a window of another app with the same id is not the target's chrome")
    var far = Rig()
    far.windows.chromeWindows = [(toolbarWindow, toolbarBounds)]
    let away = FakeComputerElement("AXButton", "Far", frame: CGRect(x: 900, y: 20, width: 40, height: 20))
    let lost = try await far.input.click(elementRequest("click", away, snapshotFrame: nil))
    #expect(code(lost) == "element_not_visible" && far.host.posted.isEmpty)
    let start = try await far.input.drag(Rig.request("drag", ["from_x": .number(5000), "from_y": .number(0), "to_x": .number(10), "to_y": .number(10)]))
    #expect(code(start) == "point_outside_window" && far.host.posted.isEmpty)
}

@Test func theChromeOfAWindowIsTheUntitledWindowsOfItsAppThatOverlapOrAdjoinIt() {
    func record(_ id: Int, _ owner: pid_t, _ bounds: CGRect, title: String = "", layer: Int = 0) -> WindowRecord {
        WindowRecord(windowID: id, pid: owner, appName: "Brave", title: title, bounds: bounds, layer: layer, zIndex: 0, isOnScreen: true)
    }
    let page = record(1, 7, CGRect(x: 0, y: 148, width: 1440, height: 752), title: "Tokyo")
    let found = SystemComputerWindows.chrome(of: 1, in: [
        record(2, 7, CGRect(x: 0, y: 33, width: 1440, height: 151)), record(3, 7, CGRect(x: 0, y: 0, width: 1440, height: 147)),
        record(4, 7, CGRect(x: 0, y: 20, width: 1440, height: 100)), record(5, 8, CGRect(x: 0, y: 33, width: 1440, height: 151)),
        record(6, 7, CGRect(x: 0, y: 33, width: 1440, height: 151), title: "Save"), record(7, 7, CGRect(x: 0, y: 33, width: 1440, height: 151), layer: 3),
        record(8, 7, CGRect(x: 0, y: 140, width: 1440, height: 1)), page
    ])
    #expect(found.map(\.window) == [2, 3], "overlapping or adjoining (within a point or two), same app, untitled, same level, visible: \(found.map(\.window))")
    #expect(SystemComputerWindows.chrome(of: 99, in: [page]).isEmpty)
}

// MARK: Aiming at an element

private func elementRequest(_ tool: String, _ element: FakeComputerElement, snapshotFrame: CGRect?, _ extra: [String: JSONValue] = [:]) -> ComputerInputRequest {
    let snapshot = ElementSnapshot(id: 1, pid: pid, windowID: window, elements: [element], frames: [snapshotFrame])
    return ComputerInputRequest(tool: tool, arguments: ComputerArguments(extra), session: "s", target: ComputerInputTarget(pid: pid, windowID: window, resolved: ResolvedElement(snapshot: snapshot, row: 0), capture: nil))
}

@Test func aTokenClickAimsAtTheElementsFrameReadAgainAndIsRefusedWhenItCannotBeRead() async throws {
    let rig = Rig()
    let moved = FakeComputerElement("AXButton", "Go", frame: CGRect(x: 300, y: 300, width: 40, height: 20))
    _ = try await rig.input.click(elementRequest("click", moved, snapshotFrame: CGRect(x: 150, y: 250, width: 20, height: 20)))
    #expect(rig.host.posted.first { $0.type == .leftMouseDown }?.location == CGPoint(x: 320, y: 310), "the live frame wins over the one saved at look time")
    let again = Rig()
    let unreadable = FakeComputerElement("AXButton", "Go", frame: nil)
    let refused = try await again.input.click(elementRequest("click", unreadable, snapshotFrame: CGRect(x: 150, y: 250, width: 20, height: 20)))
    #expect(code(refused) == "element_bounds_unavailable" && again.host.posted.isEmpty, "the frame saved at look time is stale, so it is never aimed at")
}

@Test func anElementOutsideTheWindowIsScrolledIntoViewOrRefusedCleanly() async throws {
    let rig = Rig()
    let away = FakeComputerElement("AXButton", "Far", actions: ["AXScrollToVisible"], frame: CGRect(x: 1_000, y: 1_000, width: 40, height: 20))
    away.onPerform { _ in away.edit { $0.frame = CGRect(x: 200, y: 300, width: 40, height: 20) } }
    let reply = try await rig.input.click(elementRequest("click", away, snapshotFrame: nil))
    #expect(!isError(reply) && away.performed == ["AXScrollToVisible"])
    #expect(rig.host.posted.first { $0.type == .leftMouseDown }?.location == CGPoint(x: 220, y: 310))

    let stuck = Rig()
    let fixed = FakeComputerElement("AXButton", "Far", frame: CGRect(x: 1_000, y: 1_000, width: 40, height: 20))
    let refused = try await stuck.input.click(elementRequest("click", fixed, snapshotFrame: nil))
    #expect(code(refused) == "element_not_visible" && stuck.host.posted.isEmpty && stuck.host.forwarded.isEmpty)
}

@Test func aCanvasThatNeverReportsFocusIsClickedForFocusBeforeItsKeysAndText() async throws {
    let rig = Rig()
    let grid = FakeComputerElement("AXLayoutArea", "Content Area", frame: CGRect(x: 200, y: 300, width: 40, height: 20))
    let sent = try await rig.input.pressKey(elementRequest("press_key", grid, snapshotFrame: nil, ["key": .string("down")]))
    #expect(!isError(sent) && rig.host.posted.contains { $0.type == .leftMouseDown } && rig.host.posted.contains { $0.type == .keyDown && $0.keyCode == 125 }, "\(sent)")
    let typed = try await rig.input.typeText(elementRequest("type_text", grid, snapshotFrame: nil, ["text": .string("12")]))
    #expect(!isError(typed) && typed["structuredContent"]?["delivered_chars"] == .number(2), "\(typed)")
}

// MARK: Takeover

@Test func aUserWhoTypesMidwayStopsTheRunReleasesEveryKeyAndGetsARefusal() async throws {
    let rig = Rig()
    let host = rig.host
    rig.monitor.trips = { host.posted.count >= 9 }
    let reply = try await rig.type(String(repeating: "A", count: 30))
    #expect(code(reply) == "user_took_over" && reason(reply) == "user_took_over" && isError(reply) && reply["structuredContent"]?["effect"]?.string == "refused")
    let delivered = reply["structuredContent"]?["delivered_chars"]?.double ?? -1
    #expect(delivered >= 1 && delivered < 30)
    let posted = host.posted
    #expect(posted.filter { $0.type == .keyDown }.count == posted.filter { $0.type == .keyUp }.count, "no key is left down")
    #expect(posted.count < 60 && rig.monitor.counts.started == 1 && rig.monitor.counts.stopped == 1)
}

@Test func aUserWhoTakesTheMouseMidwayStopsTheClickBeforeItPressesAnything() async throws {
    let rig = Rig()
    let host = rig.host
    rig.monitor.trips = { host.posted.count >= 6 }
    let reply = try await rig.input.click(Rig.request("click", ["x": .number(200), "y": .number(100)]))
    #expect(code(reply) == "user_took_over")
    let kinds = host.posted.map(\.type)
    #expect(kinds.allSatisfy { $0 == .mouseMoved } && kinds.count == 6, "the path stops and the user's pointer is not fought over")
    #expect(rig.monitor.counts.started == 1 && rig.monitor.counts.stopped == 1)
}

@Test func aUserWhoTakesOverBetweenPressAndReleaseStillGetsTheButtonReleased() async throws {
    let rig = Rig()
    let host = rig.host
    rig.monitor.trips = { host.posted.contains { $0.type == .leftMouseDown } }
    let reply = try await rig.input.click(Rig.request("click", clickArgs))
    #expect(code(reply) == "user_took_over")
    let kinds = host.posted.map(\.type)
    #expect(kinds.filter { $0 == .leftMouseDown }.count == 1 && kinds.last == .leftMouseUp, "the release is the last thing posted, so nothing is held")
}

@Test func aUserWhoTakesOverDuringARealDragReleasesTheButtonWhereItStands() async throws {
    let rig = Rig()
    let host = rig.host
    rig.monitor.trips = { host.posted.filter { $0.type == .leftMouseDragged }.count >= 3 }
    let reply = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(300), "to_y": .number(0)]))
    #expect(code(reply) == "user_took_over")
    let kinds = host.posted.map(\.type)
    #expect(kinds.last == .leftMouseUp && kinds.filter { $0 == .leftMouseDragged }.count == 3)
}

@Test func aPointerMovedAwayFromWhereRickPutItCountsAsTheUsersEvenWithoutAnEventTap() async throws {
    let rig = Rig()
    let host = rig.host
    let moved = LockedCount()
    let hostile = rig.make(takeover: BlindMonitor(), pause: { _ in if host.posted.count >= 3, moved.bump() == 1 { host.setLocation(CGPoint(x: 5, y: 5)) } })
    let reply = try await hostile.click(Rig.request("click", clickArgs))
    #expect(code(reply) == "user_took_over")
    #expect(!host.posted.contains { $0.type == .leftMouseDown })
}

@Test func aPointerMovedAfterRickNotedItButBeforeTheFirstCheckCountsAsTheUsers() async throws {
    struct NudgingMonitor: UserInputMonitor {
        let host: FakeRealHost
        func start() -> any UserInputWatch { host.setLocation(CGPoint(x: 5, y: 5)); return BlindWatch() }
    }
    let rig = Rig()
    let nudging = rig.make(takeover: NudgingMonitor(host: rig.host))
    let reply = try await nudging.click(Rig.request("click", clickArgs))
    #expect(code(reply) == "user_took_over")
    #expect(rig.host.posted.isEmpty, "nothing is posted against a pointer that is already the user's")
}

@Test func aPointerTheUserMovedBetweenTwoGesturesStopsTheNextBeforeAnyEventOrFrontRequest() async throws {
    let rig = Rig()
    let input = rig.input
    let first = try await input.click(Rig.request("click", clickArgs))
    #expect(!isError(first))
    let (posted, forwarded) = (rig.host.posted.count, rig.host.forwarded.count)
    rig.host.setLocation(CGPoint(x: 5, y: 5))
    let second = try await input.click(Rig.request("click", clickArgs))
    #expect(code(second) == "user_took_over")
    #expect(rig.host.posted.count == posted && rig.host.forwarded.count == forwarded, "no event goes out and the app is not brought forward against a hand that is already on the mouse")
    let third = try await input.click(Rig.request("click", clickArgs))
    #expect(!isError(third), "once the takeover is handled the session starts again from wherever the pointer is")
    #expect(rig.monitor.counts.started == 2 && rig.monitor.counts.stopped == 1)
}

@Test func aKeyTheEventTapSawBetweenTwoGesturesStopsTheNextOneToo() async throws {
    let rig = Rig()
    let input = rig.input
    _ = try await input.click(Rig.request("click", clickArgs))
    let posted = rig.host.posted.count
    rig.monitor.trips = { true }
    let typed = try await input.typeText(Rig.request("type_text", ["text": .string("hi")]))
    #expect(code(typed) == "user_took_over" && rig.host.posted.count == posted)
}

@Test func aUserWhoTakesOverBetweenKeysIsRefusedBeforeTheNextOneBringsTheAppForward() async throws {
    let rig = Rig()
    let input = rig.input
    let key = ComputerInputRequest(tool: "press_key", arguments: ComputerArguments(["key": .string("a")]), session: "s", target: ComputerInputTarget(pid: pid, windowID: nil, resolved: nil, capture: nil))
    _ = try await input.pressKey(key)
    let sent = rig.host.posted.count
    rig.monitor.trips = { true }
    let reply = try await input.pressKey(key)
    #expect(code(reply) == "user_took_over", "\(reply)")
    #expect(rig.host.forwarded == [pid] && rig.host.posted.count == sent)
}

// MARK: Plans and records

@Test func wheelDirectionsMapToSignedLinesAndAnUnknownOneHasNone() {
    #expect(PointerPlans.wheel(direction: "down", page: false)?.vertical == -1 && PointerPlans.wheel(direction: "left", page: true)?.horizontal == PointerPlans.pageLines)
    #expect(PointerPlans.wheel(direction: "sideways", page: false) == nil)
}

@Test func aMakeKeyRecordCarriesTheWindowIdAndKind() {
    let key = WindowServerRecord.makeKey(window: 9, kind: 2)
    #expect(key.count == WindowServerRecord.size && key[8] == 2 && key[0x3A] == 0x10 && key[0x20..<0x30].allSatisfy { $0 == 0xFF })
    #expect(Array(key[0x3C..<0x40]) == [9, 0, 0, 0])
}

@Test func aPointerThatMovedBeforeTheFirstCheckIsTheUsersOnceTheStartIsKnown() throws {
    var pointer = CGPoint(x: 100, y: 100)
    let seeded = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, startingAt: CGPoint(x: 100, y: 100))
    pointer = CGPoint(x: 300, y: 300)
    #expect(throws: ComputerRefusal.self) { try seeded.check() }
    let unseeded = TakeoverCheck(watch: BlindWatch(), pointer: { pointer })
    try unseeded.check()
}

@Test func theTakeoverCheckSeesTheWatchTheDriftAndOnePostedEventNotYetApplied() throws {
    final class Flag: UserInputWatch, @unchecked Sendable {
        var on = false
        var tookOver: Bool { on }
        func stop() {}
    }
    let flag = Flag()
    var pointer = CGPoint(x: 10, y: 10)
    let check = TakeoverCheck(watch: flag, pointer: { pointer })
    try check.check()
    check.posted(CGPoint(x: 10, y: 10))
    try check.check()
    check.posted(CGPoint(x: 40, y: 40))
    try check.check()
    pointer = CGPoint(x: 40, y: 42)
    try check.check()
    pointer = CGPoint(x: 100, y: 100)
    #expect(throws: ComputerRefusal.self) { try check.check() }
    pointer = CGPoint(x: 40, y: 40)
    flag.on = true
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func theTakeoverCheckAllowsAFastPathsStepLengthBeforeCallingAnOffsetTheUsers() throws {
    var pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer })
    check.posted(CGPoint(x: 100, y: 100))
    check.posted(CGPoint(x: 160, y: 100))
    pointer = CGPoint(x: 100, y: 140)
    try check.check()
    pointer = CGPoint(x: 100, y: 300)
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func rapidWatchStartsAndStopsLeaveNoThreadBehind() async throws {
    func live() -> Int { EventTapWatch.liveThreads.withLock { $0 } }
    let before = live()
    for _ in 0..<200 {
        let made = EventTapWatch(tap: { _, _ in CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil) })
        let watch = try #require(made)
        watch.stop()
        watch.stop()
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while live() > before, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(live() <= before, "every watch thread returned")
    #expect(EventTapWatch(tap: { _, _ in nil }) == nil)
}

@Test func aTakeoverAfterSomeTypingIsAPartialFailureAndOneBeforeAnyIsStillNotPerformed() {
    let partial = ActionReport(ComputerRefusal.userTookOver(["delivered_chars": .int(4), "requested_chars": .int(10)]).reply)
    let line = ActionVerdict.parse(partial.verdict("type \"hello\"", next: nil))
    #expect(partial.outcome == .failed && line?["summary"]?.string?.contains("Partially typed 4 of 10 characters before the user took over") == true && line?["hint"]?.string?.contains("Read the window below") == true, "\(String(describing: line))")
    let none = ActionReport(ComputerRefusal.userTookOver(["delivered_chars": .int(0), "requested_chars": .int(10)]).reply)
    #expect(none.outcome == .refused && none.sentence("type").hasPrefix("NOT performed"))
    #expect(ActionReport(ComputerRefusal.userTookOver().reply).outcome == .refused, "a click or drag carries no count")
}

private struct BlindMonitor: UserInputMonitor {
    func start() -> any UserInputWatch { BlindWatch() }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() -> Int { lock.withLock { value += 1; return value } }
}

@Test func theUserTookOverRefusalSaysNothingWasCompletedAndNamesItsReason() {
    let refusal = ComputerRefusal.userTookOver(["delivered_chars": .int(4)])
    #expect(refusal.tookOver && refusal.reply["structuredContent"]?["delivered_chars"] == .number(4) && refusal.reply["structuredContent"]?["effect"]?.string == "refused")
    #expect(!ComputerRefusal("invalid_argument", "x").tookOver)
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ duration: Duration) { lock.withLock { instant += duration } }
}

@Test func aPointerThatTrailsSeveralPostsBehindIsNotTheUsersHandWhileTheSystemCatchesUp() throws {
    let clock = TestClock()
    var pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, clock: { clock.now })
    try check.check()
    for step in 1...4 {
        check.posted(CGPoint(x: 100 + 30 * step, y: 100))
        clock.advance(.milliseconds(20))
        try check.check()
    }
    #expect(pointer == CGPoint(x: 100, y: 100), "the system has applied none of the four posts yet")
    pointer = CGPoint(x: 160, y: 100)
    try check.check()
}

@Test func aPointerThatNeverFollowsThePostsIsCalledTheUsersOnceTheLagHasPassed() throws {
    let clock = TestClock()
    let pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, clock: { clock.now })
    try check.check()
    check.posted(CGPoint(x: 130, y: 100))
    check.posted(CGPoint(x: 160, y: 100))
    clock.advance(TakeoverCheck.lag + .milliseconds(50))
    check.posted(CGPoint(x: 190, y: 100))
    check.posted(CGPoint(x: 220, y: 100))
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func theSpotAPointerStartedFromStopsCountingOnceItHasLeftItBehind() throws {
    let clock = TestClock()
    var pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, clock: { clock.now })
    try check.check()
    check.posted(CGPoint(x: 140, y: 100))
    check.posted(CGPoint(x: 180, y: 100))
    clock.advance(.milliseconds(400))
    pointer = CGPoint(x: 180, y: 100)
    check.posted(CGPoint(x: 180, y: 100))
    pointer = CGPoint(x: 100, y: 100)
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func noPostsMeansNoPointerComparison() throws {
    var pointer = CGPoint(x: 0, y: 0)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer })
    try check.check()
    pointer = CGPoint(x: 500, y: 500)
    try check.check()
}

@Test func mouseNoiseSpreadOverALongActionNeverAddsUpToAHandButABurstDoes() {
    var travel = HandTravel()
    var tripped = false
    for second in 0..<20 { tripped = tripped || travel.add(1, at: Double(second)) }
    #expect(!tripped, "one count a second for twenty seconds")
    #expect(!travel.add(1, at: 30) && !travel.add(1.2, at: 30.05) && travel.add(1, at: 30.1), "three points inside a burst")
}

@Test func onlyAMoveWithNoSourceProcessIsAHandAndEveryOtherEventKindIsOne() {
    #expect(HandTravel.isHand(moving: true, sourcePID: 0))
    #expect(!HandTravel.isHand(moving: true, sourcePID: 612), "another process posted it; the pointer's place is judged by the drift check")
    #expect(HandTravel.isHand(moving: false, sourcePID: 612), "a key or button from anyone but Rick is someone else on the input")
}

@Test func keysTypedWhileRicksOwnWindowHoldsTheKeyboardAreNotATakeoverButOtherKeysAre() throws {
    func tookOver(rickHasKeyboard: Bool) throws -> Bool {
        let made = EventTapWatch(tap: { _, _ in CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil) }, rickHasKeyboard: { rickHasKeyboard })
        let watch = try #require(made)
        defer { watch.stop() }
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        key.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        watch.see(.keyDown, key)
        return watch.tookOver
    }
    #expect(try !tookOver(rickHasKeyboard: true))
    #expect(try tookOver(rickHasKeyboard: false))
}

@Test func theSessionWatchStartsOnceServesEveryGestureAndEndsOnResetOnly() throws {
    let monitor = FakeMonitor()
    let session = TakeoverSession(monitor: monitor)
    var pointer = CGPoint(x: 10, y: 10)
    for _ in 0..<3 {
        let check = session.check(pointer: { pointer })
        try check.check()
        check.posted(CGPoint(x: 10, y: 10))
        check.stop()
        session.left(at: check.resting)
    }
    #expect(monitor.counts.started == 1 && monitor.counts.stopped == 0)
    pointer = CGPoint(x: 400, y: 400)
    #expect(throws: ComputerRefusal.self) { try session.check(pointer: { pointer }).check() }
    session.reset()
    #expect(monitor.counts.stopped == 1)
    try session.check(pointer: { pointer }).check()
    #expect(monitor.counts.started == 2, "after a reset the pointer is accepted where it is")
}

@Test func aClickOnRicksOwnWindowSinceTheLastGestureStartsTheWatchAndThePlaceOver() throws {
    let monitor = FakeMonitor()
    let clicked = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    let session = TakeoverSession(monitor: monitor, ownClick: { clicked.withLock { $0 } })
    var pointer = CGPoint(x: 10, y: 10)
    let first = session.check(pointer: { pointer })
    try first.check()
    first.posted(CGPoint(x: 10, y: 10))
    session.left(at: first.resting)
    pointer = CGPoint(x: 400, y: 400)
    clicked.withLock { $0 = .now }
    monitor.trips = { monitor.counts.started == 1 }
    try session.check(pointer: { pointer }).check()
    #expect(monitor.counts.started == 2 && monitor.counts.stopped == 1, "the approval card was the user answering Rick, so neither the hand's travel nor the latch carries over")
}

@Test func aClickOnRicksOwnWindowBeforeTheLastGestureChangesNothing() throws {
    let monitor = FakeMonitor()
    let session = TakeoverSession(monitor: monitor, ownClick: { .now - .seconds(5) })
    var pointer = CGPoint(x: 10, y: 10)
    let first = session.check(pointer: { pointer })
    first.posted(CGPoint(x: 10, y: 10))
    session.left(at: first.resting)
    pointer = CGPoint(x: 400, y: 400)
    #expect(throws: ComputerRefusal.self) { try session.check(pointer: { pointer }).check() }
    #expect(monitor.counts.started == 1 && monitor.counts.stopped == 0)
}

@Test func theEventTapIgnoresTheMouseWhileTheUserIsAnsweringRicksOwnWindowButNotAfter() throws {
    func tookOver(rickHasPointer: Bool) throws -> Bool {
        let made = EventTapWatch(tap: { _, _ in CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil) }, rickHasPointer: { rickHasPointer })
        let watch = try #require(made)
        defer { watch.stop() }
        let click = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))
        click.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        watch.see(.leftMouseDown, click)
        return watch.tookOver
    }
    #expect(try !tookOver(rickHasPointer: true))
    #expect(try tookOver(rickHasPointer: false))
}

@Test @MainActor func aWindowOnScreenIsLeftAloneAndOneAwayIsRestoredAndActivatedThenWaitedFor() async throws {
    var steps: [String] = []
    let here = await WindowSurfacing.run(onScreen: { true }, restore: { steps.append("restore") }, activate: { steps.append("activate") })
    #expect(here && steps.isEmpty)

    var polls = 0
    let arrived = await WindowSurfacing.run(onScreen: { polls += 1; return polls > 3 }, restore: { steps.append("restore") }, activate: { steps.append("activate") })
    #expect(arrived && steps == ["restore", "activate"] && polls == 4, "restored, then activated, then read until it showed: \(polls)")

    steps = []
    let stuck = await WindowSurfacing.run(within: .milliseconds(120), onScreen: { false }, restore: { steps.append("restore") }, activate: { steps.append("activate") })
    #expect(!stuck && steps == ["restore", "activate"], "a window that never shows is given up on after the bound")
}

@Test @MainActor func surfacingAWindowFromAnotherSpaceActivatesBeforeItWaitsAndEndsTheWaitAtTheBound() async throws {
    var log: [String] = []
    var polls = 0
    let arrived = await WindowSurfacing.run(onScreen: { polls += 1; log.append("poll"); return polls > 12 }, restore: { log.append("restore") }, activate: { log.append("activate") })
    #expect(arrived && log.first == "poll" && Array(log.dropFirst().prefix(2)) == ["restore", "activate"], "\(log)")
    #expect(WindowSurfacing.wait <= .seconds(3) && SkyLightSymbols.userFrontOptions != SkyLightSymbols.frontOptions, "the wait is bounded, and the front request is the one that switches Space")

    let started = ContinuousClock.now
    let stuck = await WindowSurfacing.run(within: .milliseconds(200), onScreen: { false }, restore: {}, activate: {})
    #expect(!stuck && ContinuousClock.now - started < .seconds(2), "a window that stays on another desktop ends the wait with a refusal, not a loop")
}

@Test func aPixelFrameScalesByTheCaptureAndRefusesAResizedWindow() throws {
    let frame = try PixelFrame(live: windowBounds, capture: CGSize(width: 800, height: 600), captured: windowBounds)
    #expect(frame.screenPoint(x: 800, y: 600) == CGPoint(x: 500, y: 500))
    let moved = try PixelFrame(live: windowBounds.offsetBy(dx: 30, dy: 0), capture: CGSize(width: 800, height: 600), captured: windowBounds)
    #expect(moved.screenPoint(x: 0, y: 0) == CGPoint(x: 130, y: 200))
    #expect(throws: PixelFrame.Failure.self) { try PixelFrame(live: CGRect(x: 0, y: 0, width: 500, height: 300), capture: CGSize(width: 800, height: 600), captured: windowBounds) }
    #expect(throws: PixelFrame.Failure.self) { try PixelFrame(live: .zero, capture: CGSize(width: 800, height: 600), captured: windowBounds) }
}

@Test func keyNamesFoldSpellingsAndModifiersAreHeldOnceEach() throws {
    #expect(ComputerKeys.code(for: "Page_Down") == 121 && ComputerKeys.code(for: "ArrowLeft") == 123 && ComputerKeys.code(for: "ESC") == 53)
    let plus = try ComputerKeys.chord(key: "+", modifiers: ["cmd"])
    #expect(plus.code == 24 && plus.flags.contains(.maskShift) && plus.flags.contains(.maskCommand))
    let twice = try ComputerKeys.chord(key: "a", modifiers: ["cmd", "command"])
    #expect(twice.modifiers.count == 1)
    #expect(throws: ComputerKeyError.self) { try ComputerKeys.chord(keys: ["cmd"]) }
    #expect(throws: ComputerKeyError.self) { try ComputerKeys.chord(key: "a", modifiers: ["hyper"]) }
}

@Test func keyFocusNoticesAreClassifiedAndTheNewestLiveTheftIsReleased() {
    let lost = KeyFocusNotice.lostKeyFocus
    #expect(KeyFocusNotice.classify(type: 21, subtype: lost, thief: 500, ownPID: 1, isGuarded: { $0 == 500 }) == .releaseAndDrop)
    #expect(KeyFocusNotice.classify(type: 21, subtype: lost, thief: 1, ownPID: 1, isGuarded: { _ in true }) == .dropOwn)
    #expect(KeyFocusNotice.classify(type: 21, subtype: lost, thief: 501, ownPID: 1, isGuarded: { $0 == 500 }) == .pass)
    #expect(KeyFocusNotice.classify(type: 5, subtype: lost, thief: 500, ownPID: 1, isGuarded: { _ in true }) == .pass)
    #expect(KeyFocusNotice.classify(type: 21, subtype: 0x1, thief: 500, ownPID: 1, isGuarded: { _ in true }) == .pass)
    var tried: [Int32] = []
    let released = KeyFocusNotice.releaseNewest(below: 10) { id in tried.append(id); return id == 8 ? 0 : 1010 }
    #expect(released == 8 && tried == [9, 8])
    #expect(KeyFocusNotice.releaseNewest(below: 10, release: { _ in 1010 }) == nil)
}

@Test func aKeyFocusLeaseEndsOnceEvenWhenEndedAndDropped() {
    let ends = OSAllocatedUnfairLock(initialState: 0)
    do {
        let lease = KeyFocusLease { ends.withLock { $0 += 1 } }
        lease.end(); lease.end()
    }
    #expect(ends.withLock { $0 } == 1)
}

@Test func theSettingsFileGateIsOnUnlessAppControlIsOff() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pointer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = RickHome(root: root)
    #expect(ComputerPointerSetting.enabled(home: home), "no file")
    for (text, expected) in [("{}", true), (#"{"app_control": true}"#, true), (#"{"app_control": false}"#, false), (#"{"computer_real_pointer": false}"#, true), ("{ not json", true), ("", true)] {
        try Data(text.utf8).write(to: home.settings)
        #expect(ComputerPointerSetting.enabled(home: home) == expected, "\(text)")
    }
}

@Test func nothingInTheComputerSourcesReachesTheGlobalEventQueue() throws {
    let folder = Bundle.module.resourceURL!.appendingPathComponent("Sources/RComputer/Computer")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
    #expect(!files.isEmpty)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        // Only the real-pointer host may post to the HID tap; every other path is addressed to one process.
        let hid = !text.contains(".post(tap:") && !text.contains("hidEventTap")
        #expect(hid || file.lastPathComponent == "RealPointer.swift", "\(file.lastPathComponent)")
        #expect(!text.contains("CGWarpMouseCursorPosition") && !text.contains("CGDisplayMoveCursorToPoint"), "\(file.lastPathComponent)")
    }
}

@Test func burstTypingBatchesTextIntoPayloadsAndKeepsReturnAndTabAsKeys() {
    let keys = "hello world\n\tok".map { TypedKey.resolve($0, keymap: nil) }
    let events = BurstTyping.plan(keys)
    let downs = events.filter(\.down)
    #expect(downs.map(\.span).reduce(0, +) == keys.count && downs.allSatisfy { $0.span <= BurstTyping.chunk })
    #expect(downs.map(\.text) == ["hell", "o wo", "rld", "\r", nil, "ok"] && downs.map(\.code).dropFirst(3).prefix(2) == [36, 48], "Return carries its character, Tab none")
    #expect(zip(events, events.dropFirst()).allSatisfy { $1.at - $0.at >= BurstTyping.gap - 1e-9 }, "a key is never up before the gap the page needs")
    #expect(events.last?.at ?? 0 < HumanTyping.estimate(characters: keys.count) / 8, "far faster than a person's rhythm")
}

