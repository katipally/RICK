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

    @Test func aClosedInlineTagIsStrippedAndRead() {
        let (text, replies) = QuickReplies.split("Do you prefer rain or sun? [replies: Rain | Sun]", final: true)
        #expect(text == "Do you prefer rain or sun?")
        #expect(replies == ["Rain", "Sun"])
    }

    @Test func aPartialInlineTagWhileStreamingIsHeldBack() {
        #expect(QuickReplies.split("Do you prefer rain or sun? [repl", final: false) == ("Do you prefer rain or sun?", []))
        #expect(QuickReplies.split("Do you prefer rain or sun? [replies: Rain | Su", final: false) == ("Do you prefer rain or sun?", []))
    }

    @Test func aBracketMidSentenceStaysTextWhileStreaming() {
        let text = "See [replies: not a line] here."
        #expect(QuickReplies.split(text, final: false) == (text, []))
    }

    @Test func anUnclosedInlineTagIsDroppedOnceFinal() {
        #expect(QuickReplies.split("Done. [replies: Yes | No", final: true) == ("Done.", []))
        #expect(QuickReplies.split("Keep[replies: this", final: true) == ("Keep[replies: this", []))
    }

    @Test func anOwnLineTagIsReadWhileStreaming() {
        #expect(QuickReplies.split("Shall I book it?\n[replies: Yes | No]", final: false) == ("Shall I book it?", ["Yes", "No"]))
    }

    @Test func aBareTrailingListIsStrippedAndRead() {
        let (text, replies) = QuickReplies.split("Want more detail?\n[Yes | No | Tell me more]", final: true)
        #expect(text == "Want more detail?")
        #expect(replies == ["Yes", "No", "Tell me more"])
        #expect(QuickReplies.split("Want more detail? [Yes | No]", final: false) == ("Want more detail?", ["Yes", "No"]))
    }

    @Test func aBareListInTheMiddleStaysText() {
        let text = "Pick [Yes | No] now, then continue."
        #expect(QuickReplies.split(text, final: true) == (text, []))
        let lines = "Choices: [Yes | No]\nThen we go."
        #expect(QuickReplies.split(lines, final: true) == (lines, []))
    }

    @Test func aMarkdownLinkStaysText() {
        let text = "Read the [docs | guide](https://example.com)"
        #expect(QuickReplies.split(text, final: true) == (text, []))
        let single = "See [the docs]"
        #expect(QuickReplies.split(single, final: true) == (single, []))
    }

    @Test func aSingleBracketedItemStaysText() {
        let text = "Done. [Yes]"
        #expect(QuickReplies.split(text, final: true) == (text, []))
    }

    @Test func aBareListWithABadOptionStaysText() {
        let long = String(repeating: "x", count: QuickReplies.maxLength + 1)
        for text in ["Ok?\n[Yes | ]", "Ok?\n[Yes | \(long)]", "Ok?\n[Yes | yes]", "Ok?\n[Yes | [No]]"] {
            #expect(QuickReplies.split(text, final: true) == (text, []))
        }
    }

    @Test func aBareListStillArrivingIsHeldBackThenKeptIfNeverClosed() {
        #expect(QuickReplies.split("Want more? [Yes | No", final: false) == ("Want more?", []))
        #expect(QuickReplies.split("Want more? [Yes | No", final: true) == ("Want more? [Yes | No", []))
    }

    @Test func instructionRequiresTheTagWithAnExample() {
        #expect(QuickReplies.instruction.contains("must start with \"[replies:\""))
        #expect(QuickReplies.chatInstruction.contains("[replies: Yes, do it | Not now]"))
    }

    @Test func chatInstructionLeavesOutTheStatusClause() {
        #expect(!QuickReplies.chatInstruction.contains("STATUS"))
        #expect(QuickReplies.instruction.contains("STATUS"))
    }
}
