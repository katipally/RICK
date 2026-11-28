import Testing
@testable import RChat

struct QuickRepliesTests {
    @Test func theLastLineIsTakenOutAndRead() {
        let (text, replies) = QuickReplies.split("Shall I book it?\n[replies: Yes, book it | Not now | Change the time]", final: true)
        #expect(text == "Shall I book it?")
        #expect(replies == ["Yes, book it", "Not now", "Change the time"])
    }

    @Test func aLineStillArrivingIsHeldBack() {
        #expect(QuickReplies.split("Shall I book it?\n[repl", final: false).text == "Shall I book it?")
        #expect(QuickReplies.split("Shall I book it?\n[replies: Yes | No", final: false) == ("Shall I book it?", []))
    }

    @Test func aLineThatNeverClosesIsDropped() {
        #expect(QuickReplies.split("Done.\n[replies: Yes | No", final: true) == ("Done.", []))
    }

    @Test func bracketsAnywhereElseStayText() {
        let text = "See [replies: not a line] here."
        #expect(QuickReplies.split(text, final: true) == (text, []))
    }

    @Test func badRepliesAreLeftOut() {
        let long = String(repeating: "x", count: QuickReplies.maxLength + 1)
        let (_, replies) = QuickReplies.split("Ok?\n[replies: Yes | yes | \(long) |  | One | Two | Three]", final: true)
        #expect(replies == ["Yes", "One", "Two"])
    }
}
