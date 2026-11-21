import Testing
@testable import RChat

struct SpokenProgressTests {
    private let t0 = ContinuousClock.now

    @Test func theFirstNoteWaitsThreeSecondsThenNotesKeepThirtySecondsApartUpToThree() {
        var progress = SpokenProgress()
        func note(_ seconds: Int, label: String = "web", spoken: Bool = false) -> String? {
            progress.note(label: label, elapsed: .seconds(seconds), spokenSoFar: spoken, now: t0 + .seconds(seconds))
        }
        #expect(note(2) == nil)
        #expect(note(3) == "Still searching the web.")
        #expect(note(32) == nil)
        #expect(note(33, label: "click") == "Still clicking.")
        #expect(note(62) == nil)
        #expect(note(63, label: "") == "Still working on it.")
        #expect(note(200) == nil, "at most three per run")
    }

    @Test func browseScheduleTaskAndCardEachHaveTheirOwnSentence() {
        let said = ["browse", "schedule", "task", "card"].map { label -> String? in
            var progress = SpokenProgress()
            return progress.note(label: label, elapsed: .seconds(30), spokenSoFar: false, now: t0)
        }
        #expect(said == ["Still using Chrome.", "Still scheduling.", "Still working with a task.", "Still making a card."])
    }

    @Test func nothingIsSaidOverARunThatIsAlreadyBeingRead() {
        var progress = SpokenProgress()
        #expect(progress.note(label: "web", elapsed: .seconds(40), spokenSoFar: true, now: t0) == nil)
        #expect(progress.note(label: "web", elapsed: .seconds(40), spokenSoFar: false, now: t0) != nil, "a refusal does not use up a note")
    }

    @Test func thePhraseComesFromTheToolNameNeverItsArguments() {
        var progress = SpokenProgress()
        #expect(progress.note(label: "mcp_github_search", elapsed: .seconds(30), spokenSoFar: false, now: t0) == "Still calling a tool.")
        #expect(progress.note(label: "hunter2 /Users/yash/secret", elapsed: .seconds(100), spokenSoFar: false, now: t0 + .seconds(100)) == "Still working on it.")
    }

    @Test func aBatchHasNoVerbOfItsOwnAndAnUnknownLabelFallsBack() {
        let said = ["run_steps", "list_windows", "click_typo"].map { label -> String? in
            var progress = SpokenProgress()
            return progress.note(label: label, elapsed: .seconds(30), spokenSoFar: false, now: t0)
        }
        #expect(said == ["Still using your Mac.", "Still looking around.", "Still working on it."])
    }

    @Test func everyDriverToolWithAVerbSaysWhatItIsDoingAndNothingPrivate() {
        let said = ["click", "double_click", "type_text", "set_value", "hotkey", "press_key", "scroll", "drag", "launch_app", "invoke_menu", "set_window_frame", "bring_to_front",
                    "get_window_state", "get_desktop_state", "list_apps", "move_cursor", "verify_state", "replay_demo"].map { label -> String? in
            var progress = SpokenProgress()
            return progress.note(label: label, elapsed: .seconds(30), spokenSoFar: false, now: t0)
        }
        #expect(said == ["Still clicking.", "Still clicking.", "Still typing.", "Still typing.", "Still pressing keys.", "Still pressing keys.", "Still scrolling.", "Still dragging.", "Still opening an app.",
                         "Still choosing from a menu.", "Still arranging windows.", "Still arranging windows.", "Still reading a window.", "Still looking at your screen.", "Still looking around.",
                         "Still moving the pointer.", "Still checking the result.", "Still replaying a skill."])
        for tool in DriverToolNames.all where tool != "run_steps" {
            var progress = SpokenProgress()
            #expect(progress.note(label: tool, elapsed: .seconds(30), spokenSoFar: false, now: t0) != "Still working on it.", "\(tool)")
        }
    }
}
