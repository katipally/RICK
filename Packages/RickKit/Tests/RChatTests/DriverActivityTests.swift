import Testing
@testable import RChat

struct DriverActivityTests {
    private func line(_ tool: String, _ arguments: [String: JSONValue] = [:], app: String? = nil, element: String? = nil, more: Int = 0) -> String {
        DriverActivity.line(tool, arguments, app: app, element: element, more: more)
    }

    @Test func aClickNamesItsControlAndItsApp() {
        #expect(line("click", app: "Notion", element: "New page") == "Clicking New page in Notion")
        #expect(line("double_click", element: "New page") == "Clicking New page")
        #expect(line("right_click", app: "Notion") == "Clicking in Notion")
        #expect(line("click") == "Clicking")
    }

    @Test func typingPressingAndOpeningSayWhereAndWhat() {
        #expect(line("type_text", app: "Notion") == "Typing in Notion")
        #expect(line("set_value", element: "Search") == "Typing in Search")
        #expect(line("type_text") == "Typing")
        #expect(line("hotkey", ["keys": .array([.string("cmd"), .string("n")])], app: "Notion") == "Pressing ⌘N")
        #expect(line("press_key", ["key": .string("v"), "modifiers": .array([.string("shift"), .string("cmd")])]) == "Pressing ⇧⌘V")
        #expect(line("press_key", ["key": .string("page_down")]) == "Pressing Page down")
        #expect(line("press_key") == "Pressing keys")
        #expect(line("launch_app", app: "Notion") == "Opening Notion")
        #expect(line("launch_app") == "Opening an app")
    }

    @Test func menusWindowsAndReadsKeepToTheirOwnWords() {
        #expect(line("invoke_menu", ["path": .array([.string("File"), .string("Open Folder…")])]) == "Choosing File > Open Folder…")
        #expect(line("invoke_menu") == "Choosing a menu item")
        #expect(line("set_window_frame", app: "Notion") == "Moving window")
        #expect(line("bring_to_front", app: "Notion") == "Switching to Notion")
        #expect(line("get_window_state", app: "Notion") == "Reading Notion")
        #expect(line("zoom") == "Reading window")
        #expect(line("get_desktop_state") == "Reading screen")
        #expect(line("list_apps") == "Looking around")
        #expect(line("scroll", app: "Notion") == "Scrolling in Notion")
        #expect(line("drag") == "Dragging")
        #expect(line("verify_state") == "Checking the result")
        #expect(line("replay_demo") == "Replaying a skill")
    }

    @Test func aBatchIsNamedByItsFirstStepAndCountsTheRest() {
        #expect(line("click", app: "Notion", element: "New page", more: 2) == "Clicking New page in Notion +2")
        #expect(line("run_steps") == "Running steps")
        #expect(line("something_new") == "Using your Mac")
    }

    @Test func aLongNameIsCutAndBlankOnesAreIgnored() {
        let long = String(repeating: "w", count: 200)
        let shown = line("click", app: "Notion", element: long)
        #expect(shown == "Clicking \(String(repeating: "w", count: DriverActivity.nameLimit - 1))… in Notion")
        #expect(line("click", app: "Notion", element: "  \n ") == "Clicking in Notion")
        #expect(line("click", element: "New\n  page") == "Clicking New page")
    }

    @Test func everyToolOfTheDriverHasAVerbOrIsOneTheHostWordsItself() {
        let unworded = DriverToolNames.all.filter { DriverActivity.verb(of: $0) == nil }
        #expect(unworded == ["run_steps"])
    }

    @Test func keyGlyphsFollowTheCursorPillsOrder() {
        #expect(DriverActivity.keyGlyphs(["cmd", "n"]) == "⌘N")
        #expect(DriverActivity.keyGlyphs(["cmd", "shift", "z"]) == "⇧⌘Z")
        #expect(DriverActivity.keyGlyphs(["super", "alt", "shift", "ctrl", "k"]) == "⌃⌥⇧⌘K")
        #expect(DriverActivity.keyGlyphs(["return"]) == "Return")
        #expect(DriverActivity.keyGlyphs(["cmd"]) == "⌘")
        #expect(DriverActivity.keyGlyphs([" ", ""]) == nil)
    }
}
