import Testing
@testable import RToolsCore

struct PageTests {
    @Test func shortTextIsReturnedWhole() {
        #expect(Page.text("hello", offset: nil) == "hello")
        #expect(Page.text("", offset: nil) == "(empty)")
    }

    @Test func longTextResumesWhereTheWindowEnded() {
        let window = Page.text("abcdefghij", offset: nil, limit: 4)
        #expect(window == "abcd\n[more available: 6 characters left. Call again with offset=4]")
        #expect(Page.text("abcdefghij", offset: 8, limit: 4) == "ij")
        #expect(Page.text("abcdefghij", offset: 10) == "(no more text; length 10)")
    }

    @Test func linesResumeAfterTheLastOneShown() {
        let rows = (1...5).map { "row \($0)" }
        #expect(Page.lines(rows, offset: nil, size: 2) == "row 1\nrow 2\n[showing 1-2 of 5. More available: call again with offset=2]")
        #expect(Page.lines([], offset: nil) == "No results.")
    }
}
