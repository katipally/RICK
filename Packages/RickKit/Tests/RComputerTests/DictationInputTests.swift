import Foundation
import Testing
@testable import RComputer

@Suite struct DictationInputTests {
    private let mine: [[String: Data]] = [["public.utf8-plain-text": Data("mine".utf8)], ["public.png": Data([1, 2])]]

    @Test func pasteMarksTheTextTransientAndGivesEveryItemBack() async throws {
        let board = FakeClipboard(mine)
        var during: [[String: Data]] = []
        let done = try await BorrowedPaste(clipboard: board).run("hello", settle: .zero) { during = board.items }
        #expect(done)
        #expect(during.first?["org.nspasteboard.TransientType"] != nil)
        #expect(during.first?["public.utf8-plain-text"] == Data("hello".utf8))
        #expect(board.items == mine)
    }

    @Test func pasteLeavesTheClipboardAloneWhenSomethingElseWasCopiedMeanwhile() async throws {
        let board = FakeClipboard(mine)
        let other: [[String: Data]] = [["public.utf8-plain-text": Data("newer".utf8)]]
        _ = try await BorrowedPaste(clipboard: board).run("hello", settle: .zero) { _ = board.write(other) }
        #expect(board.items == other)
    }

    @Test func anUnreadableClipboardIsNotBorrowed() async throws {
        let board = FakeClipboard(mine)
        board.unreadable = true
        let done = try await BorrowedPaste(clipboard: board).run("hello", settle: .zero) { Issue.record("pressed") }
        #expect(!done)
        #expect(board.writes == 0)
    }

    @Test func theClipboardIsRestoredWhenThePressFails() async {
        let board = FakeClipboard(mine)
        struct Lost: Error {}
        _ = try? await BorrowedPaste(clipboard: board).run("hello", settle: .zero) { throw Lost() }
        #expect(board.items == mine)
    }
}
