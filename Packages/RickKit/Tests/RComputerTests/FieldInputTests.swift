import AppKit
import CoreGraphics
import Foundation
import Testing
import os
@testable import RComputer

@Suite struct FieldInputTests {
    private let mine: [[String: Data]] = [["public.utf8-plain-text": Data("mine".utf8)], ["public.png": Data([1, 2])]]

    @Test func pasteMarksTheTextTransientAndGivesEveryItemBack() async throws {
        let board = FakeClipboard(mine)
        var during: [[String: Data]] = []
        let paste = BorrowedPaste(clipboard: board)
        let done = try await paste.run("hello", settle: .zero) { during = board.items }
        await paste.idle()
        #expect(done)
        #expect(during.first?["org.nspasteboard.TransientType"] != nil)
        #expect(during.first?["public.utf8-plain-text"] == Data("hello".utf8))
        #expect(board.items == mine)
    }

    @Test func pasteLeavesTheClipboardAloneWhenSomethingElseWasCopiedMeanwhile() async throws {
        let board = FakeClipboard(mine)
        let other: [[String: Data]] = [["public.utf8-plain-text": Data("newer".utf8)]]
        let paste = BorrowedPaste(clipboard: board)
        _ = try await paste.run("hello", settle: .zero) { _ = board.write(other) }
        await paste.idle()
        #expect(board.items == other)
    }

    @Test func anUnreadableClipboardIsNotBorrowed() async throws {
        let board = FakeClipboard(mine)
        board.unreadable = true
        let done = try await BorrowedPaste(clipboard: board).run("hello", settle: .zero) { Issue.record("pressed") }
        #expect(!done)
        #expect(board.writes == 0)
    }

    @Test func theRunReturnsBeforeTheClipboardIsGivenBack() async throws {
        let board = FakeClipboard(mine)
        let paste = BorrowedPaste(clipboard: board)
        let started = ContinuousClock.now
        _ = try await paste.run("hello", settle: .seconds(1)) {}
        #expect(ContinuousClock.now - started < .milliseconds(500))
        #expect(board.items.first?["public.utf8-plain-text"] == Data("hello".utf8))
        await paste.idle()
        #expect(board.items == mine)
    }

    @Test func aPasteStartedBeforeTheLastGaveBackStillRestoresTheRealClipboard() async throws {
        let board = FakeClipboard(mine)
        let paste = BorrowedPaste(clipboard: board)
        _ = try await paste.run("one", settle: .milliseconds(200)) {}
        _ = try await paste.run("two", settle: .zero) {}
        await paste.idle()
        #expect(board.items == mine)
    }

    @Test func theClipboardIsRestoredWhenThePressFails() async {
        let board = FakeClipboard(mine)
        struct Lost: Error {}
        _ = try? await BorrowedPaste(clipboard: board).run("hello", settle: .zero) { throw Lost() }
        #expect(board.items == mine)
    }

    @Test func pastesStartedTogetherTakeTurnsAndNeverBorrowEachOthersText() async throws {
        let board = FakeClipboard(mine)
        let paste = BorrowedPaste(clipboard: board, settle: .milliseconds(20))
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let onBoard: @Sendable () -> String = { String(decoding: board.items.first?["public.utf8-plain-text"] ?? Data(), as: UTF8.self) }
        async let first = paste.run("one") { try await Task.sleep(for: .milliseconds(20)); seen.withLock { $0.append(onBoard()) } }
        async let second = paste.run("two") { try await Task.sleep(for: .milliseconds(20)); seen.withLock { $0.append(onBoard()) } }
        _ = try await (first, second)
        await paste.idle()
        #expect(seen.withLock { $0 }.sorted() == ["one", "two"], "each press saw its own text")
        #expect(board.items == mine, "the user's clipboard, not a paste's text, is what ends up back")
    }

    @Test func theEndOfTheAppGivesTheClipboardBackWithoutWaitingForTheSettleTime() async throws {
        let board = FakeClipboard(mine)
        let paste = BorrowedPaste(clipboard: board, settle: .seconds(30))
        _ = try await paste.run("hello") {}
        #expect(board.items != mine)
        paste.giveBackNow()
        #expect(board.items == mine)
        let started = ContinuousClock.now
        await paste.idle()
        #expect(ContinuousClock.now - started < .seconds(1), "the next paste is not held up by the settle time that was cut short")
    }

    @Test func theMarkIsTheCountTheClearingMadeSoACopyRightAfterItIsNotTakenForOurs() async throws {
        let board = NSPasteboard(name: NSPasteboard.Name("rick.test.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let clipboard = SystemClipboard(board: board)
        let mark = clipboard.write([["public.utf8-plain-text": Data("hi".utf8)]])
        #expect(mark == clipboard.changeCount)
        board.clearContents()
        board.setString("theirs", forType: .string)
        #expect(clipboard.changeCount != mark)
        let paste = BorrowedPaste(clipboard: clipboard, settle: .zero)
        _ = try await paste.run("hello") { board.clearContents(); board.setString("newer", forType: .string) }
        await paste.idle()
        #expect(board.string(forType: .string) == "newer")
    }

    @Test func aClipboardLargerThanTheLimitIsNotCopiedAndSoNotBorrowed() async throws {
        let board = NSPasteboard(name: NSPasteboard.Name("rick.test.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let clipboard = SystemClipboard(board: board, maxBytes: 10)
        _ = SystemClipboard(board: board).write([["public.utf8-plain-text": Data(repeating: 65, count: 20)]])
        #expect(clipboard.contents() == nil)
        #expect(SystemClipboard(board: board).contents()?.first?["public.utf8-plain-text"]?.count == 20)
        let borrowed = try await BorrowedPaste(clipboard: clipboard, settle: .zero).run("hello") { Issue.record("pressed") }
        #expect(!borrowed)
    }
}

/// Records every key event posted, and lets a test act the moment one goes out.
private final class EventHost: RealPointerHost, @unchecked Sendable {
    struct Event: Equatable { var code: Int64; var down: Bool }
    private let lock = OSAllocatedUnfairLock(initialState: (events: [Event](), front: true))
    var onPost: @Sendable (Event) -> Void = { _ in }
    var events: [Event] { lock.withLock { $0.events } }
    func loseFront() { lock.withLock { $0.front = false } }
    func post(_ event: CGEvent) {
        // The system reports a modifier key as a change of flags, not as a key event: it is down while its flag is set.
        let held = !event.flags.intersection([.maskShift, .maskAlternate, .maskCommand, .maskControl]).isEmpty
        let entry = Event(code: event.getIntegerValueField(.keyboardEventKeycode), down: event.type == .flagsChanged ? held : event.type == .keyDown)
        lock.withLock { $0.events.append(entry) }
        onPost(entry)
    }
    var location: CGPoint { .zero }
    func bringForward(pid: pid_t, window: Int?) async -> Bool { true }
    func isFrontmost(pid: pid_t) async -> Bool { lock.withLock { $0.front } }
}

@Suite struct ShortcutPressTests {
    @Test func aChordGoesOutWithItsModifiersHeldAndReleasedAfterIt() async throws {
        let host = EventHost()
        let chord = try #require(ComputerKeys.command("a", layout: nil))
        try await FieldInput.press(chord, into: 1, host: host)
        #expect(host.events == [.init(code: 55, down: true), .init(code: 0, down: true), .init(code: 0, down: false), .init(code: 55, down: false)])
    }

    @Test func aChordIsNotPostedWhenTheAppIsNotInFront() async throws {
        let host = EventHost()
        host.loseFront()
        let chord = try #require(ComputerKeys.command("a", layout: nil))
        await #expect(throws: FieldInput.Refused.self) { try await FieldInput.press(chord, into: 1, host: host) }
        #expect(host.events.isEmpty)
    }
}

@Suite struct TypingRunTests {
    private let text = String(repeating: "type it ", count: 6)

    @Test func aRunThatFinishesIsWhole() async throws {
        let host = EventHost()
        let run = try await FieldInput.type(text, into: 1, host: host, seed: 7)
        #expect(run.isWhole && run.landed == text.count && run.stopped == nil)
        #expect(host.events.filter(\.down).count == text.count && host.events.filter { !$0.down }.count == text.count)
    }

    @Test func aRunThatLosesTheFrontSaysHowFarItGotAndLeavesNoKeyDown() async throws {
        let host = EventHost()
        host.onPost = { [unowned host] event in if event.down, host.events.filter(\.down).count == 12 { host.loseFront() } }
        let run = try await FieldInput.type(text, into: 1, host: host, seed: 7)
        #expect(!run.isWhole && run.stopped == "The app lost the front")
        #expect(run.landed > 0 && run.landed < text.count)
        #expect(run.landed == host.events.filter(\.down).count, "every character counted as landed had its key go down")
        #expect(host.events.filter(\.down).count == host.events.filter { !$0.down }.count, "and none is left held")
    }

    @Test func modifiersAndKeysStillDownAreReleasedWhenTheTaskIsCancelledMidRun() async {
        let shift = KeyboardKeymap.shiftCode
        func key(_ at: Double, _ code: CGKeyCode, down: Bool, modifier: Bool = false, flags: CGEventFlags = []) -> KeyEvent {
            KeyEvent(at: at, code: code, down: down, flags: flags, text: nil, isModifier: modifier, index: 0)
        }
        let events = [key(0.05, shift, down: true, modifier: true, flags: .maskShift), key(0.06, 0, down: true, flags: .maskShift),
                      key(0.4, 0, down: false, flags: .maskShift), key(0.4, shift, down: false, modifier: true)]
        let host = EventHost()
        let box = OSAllocatedUnfairLock<Task<FieldInput.Typed, Never>?>(initialState: nil)
        host.onPost = { event in if event.down, event.code == 0 { box.withLock { $0 }?.cancel() } }
        let task = Task { await FieldInput.play(events, characters: 2, into: 1, host: host) }
        box.withLock { $0 = task }
        let run = await task.value
        #expect(run.stopped != nil && !run.isWhole)
        let ups = host.events.filter { !$0.down }.map(\.code)
        #expect(ups.contains(Int64(shift)) && ups.contains(0), "Shift and the key under it were let go: \(host.events)")
        #expect(ups.firstIndex(of: 0).map { $0 < ups.firstIndex(of: Int64(shift))! } == true, "the key goes up before the modifier")
    }

    @Test func heldKeysReleaseKeysBeforeModifiersAndOnlyWhatIsStillDown() {
        var held = HeldKeys()
        func event(_ code: CGKeyCode, down: Bool, modifier: Bool) -> KeyEvent { KeyEvent(at: 0, code: code, down: down, flags: .maskShift, text: "x", isModifier: modifier, index: 0) }
        held.note(event(56, down: true, modifier: true))
        held.note(event(0, down: true, modifier: false))
        held.note(event(11, down: true, modifier: false))
        held.note(event(11, down: false, modifier: false))
        #expect(held.releases.map(\.code) == [0, 56])
        #expect(held.releases.allSatisfy { !$0.down && $0.flags.isEmpty })
    }
}

/// A pasteboard held in memory, with the change count the real one keeps.
private final class FakeClipboard: ClipboardHost, @unchecked Sendable {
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
