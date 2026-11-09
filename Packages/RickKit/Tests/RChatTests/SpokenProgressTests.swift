import Testing
@testable import RChat

struct SpokenProgressTests {
    private let t0 = ContinuousClock.now

    @Test func theFirstNoteWaitsTwentySecondsThenNotesKeepThirtySecondsApartUpToThree() {
        var progress = SpokenProgress()
        func note(_ seconds: Int, label: String = "web", spoken: Bool = false) -> String? {
            progress.note(label: label, elapsed: .seconds(seconds), spokenSoFar: spoken, now: t0 + .seconds(seconds))
        }
        #expect(note(19) == nil)
        #expect(note(20) == "Still searching the web.")
        #expect(note(49) == nil)
        #expect(note(50, label: "computer") == "Still using your Mac.")
        #expect(note(79) == nil)
        #expect(note(80, label: "") == "Still working on it.")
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
}
