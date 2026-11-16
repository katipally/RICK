@testable import Rick
import AppKit
import OSLog
import RChat
import RCore
import RHome
import RStore
import SwiftUI
import XCTest

/// The real notch, on screen, through the transitions of a turn. SwiftUI reports a layout that feeds back into itself as a runtime warning, which these tests read from the log.
@MainActor
final class LayoutFeedbackTests: XCTestCase {
    private struct Rig {
        let vm: NotchViewModel
        let chat: ChatStore
        let window: NotchWindow
        let root: URL
    }

    private var marks: [(Date, String)] = []

    /// A paragraph-and-list reply of about `count` words.
    private static func words(_ count: Int, seed: Int = 0) -> String {
        var paragraphs: [String] = []
        var made = 0, n = seed
        while made < count {
            n += 1
            let body = (0..<min(60, count - made)).map { "word\(($0 * 7 + n) % 97)" }.joined(separator: " ")
            paragraphs.append(n % 4 == 0 ? "- item \(n): \(body)\n- item \(n + 1): \(body.prefix(80))" : "A paragraph with **bold \(n)** and `code\(n)` then \(body).")
            made += 60
        }
        return paragraphs.joined(separator: "\n\n")
    }

    /// The panel as the app builds it, with earlier turns in the chat, opened once and closed again so first-mount layout is behind it.
    private func makeRig(turns: Int = 3, words: Int = 400) async throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-feedback-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        let window = NotchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow], backing: .buffered, defer: false)
        let hosting = NotchHostingView(rootView: NotchView(vm: vm, core: chat.core, chat: chat, voice: nil))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        vm.attach(window: window)
        window.orderFrontRegardless()
        for index in 0..<turns {
            chat.messages.append(.user(id: "u\(index)", content: [.text("question \(index)")]))
            chat.messages.append(DisplayMessage(id: "a\(index)", role: .assistant, reply: Reply(text: Self.words(words, seed: index))))
        }
        vm.open(on: .chats)
        await pause(1.2)
        vm.close()
        await pause(1.2)
        vm.open(on: .chats)
        await pause(1.2)
        return Rig(vm: vm, chat: chat, window: window, root: root)
    }

    private func finish(_ rig: Rig) {
        rig.vm.close()
        rig.window.orderOut(nil)
        try? FileManager.default.removeItem(at: rig.root)
    }

    private func pause(_ seconds: Double) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(8)) }
    }

    private func mark(_ name: String) { marks.append((Date(), name)) }

    /// Every layout warning since `start`, each with when it came and the step of the turn it followed.
    private func warnings(since start: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start))
            .filter { $0.date >= start && ($0.composedMessage.contains("multiple times per frame") || $0.composedMessage.contains("cycling between")) }
            .map { entry in "\(String(format: "%.2f", entry.date.timeIntervalSince(start))) s after \(marks.last { $0.0 <= entry.date }?.1 ?? "start"): \(entry.composedMessage)" }
    }

    /// The send as the chat store makes it: the run starts, the panel closes onto the pill, and the user's message lands a moment later.
    private func send(_ chat: ChatStore, id: String) async {
        mark("send \(id)")
        chat.phase = .responding
        chat.runID += 1
        chat.beginWorking()
        await pause(0.03)
        chat.messages.append(.user(id: "u-\(id)", content: [.text("write me a long answer")]))
    }

    private func useTool(_ chat: ChatStore, id: String) async {
        mark("tool \(id)")
        var reply = Reply()
        let event = RickEvent.toolStarted(name: "files", id: "t-\(id)", argument: "read notes.md")
        reply.apply(event)
        chat.track(event)
        chat.messages[chat.messages.count - 1].reply = reply
        await pause(0.4)
        reply.apply(.toolFinished(name: "files", id: "t-\(id)", status: .done, result: "ok", ms: 400))
        chat.messages[chat.messages.count - 1].reply = reply
        await pause(0.3)
    }

    /// The reply's text arriving in snapshots of `step` words every `interval` seconds, or all at once.
    private func stream(_ chat: ChatStore, id: String, text: String, step: Int? = nil) async {
        mark("reply \(id)")
        if !chat.messages.contains(where: { $0.id == id }) { chat.beginReply(id) }
        let index = chat.messages.firstIndex { $0.id == id } ?? chat.messages.count - 1
        var reply = chat.messages[index].reply
        let all = text.split(separator: " ", omittingEmptySubsequences: false)
        var shown = 0
        while shown < all.count {
            shown = min(all.count, shown + (step ?? all.count))
            reply.apply(.textSnapshot(text: all[..<shown].joined(separator: " ")))
            chat.messages[index].reply = reply
            if step != nil { await pause(0.05) }
        }
    }

    private func end(_ chat: ChatStore, id: String) {
        mark("end \(id)")
        guard let index = chat.messages.firstIndex(where: { $0.id == id }) else { return }
        var reply = chat.messages[index].reply
        reply.finish(.complete)
        chat.messages[index].reply = reply
        chat.phase = .idle
        chat.track(.turnEnded(status: .completed, outcome: nil))
    }

    /// Geometry, scroll and onChange handlers that cycle are a layout feeding back into itself. A reply's text layout reported twice in one frame is not,
    /// but MarkdownUI lays out a new block twice, once before its margins are known, so that one is only reported.
    private func assertNoFeedback(_ found: [String], _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        print("LAYOUTFEEDBACK \(name): \(found.count)\n" + found.joined(separator: "\n"))
        XCTAssertEqual(found.filter { !$0.contains("LayoutKey") }, [], name, file: file, line: line)
        XCTExpectFailure("A block of a streamed reply is laid out twice in a frame by MarkdownUI", options: .nonStrict()) {
            XCTAssertEqual(found.filter { $0.contains("LayoutKey") }, [], name, file: file, line: line)
        }
    }

    /// The transcript's scroll view: the tallest one.
    private func transcript(in view: NSView) -> NSScrollView? {
        func all(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return all(view).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    /// Three turns as the panel lives them: sent from the open panel, which collapses onto the pill, answered while it is closed, and the answer opening it.
    private func turns(_ rig: Rig, name: String, tools: Bool = false, words: Int = 500, step: Int? = nil) async throws {
        let start = Date()
        for n in 1...3 {
            await send(rig.chat, id: "\(n)")
            if tools {
                rig.chat.beginReply("r\(n)")
                await pause(0.6)
                await useTool(rig.chat, id: "\(n)")
            }
            await pause(0.6)
            await stream(rig.chat, id: "r\(n)", text: Self.words(words, seed: n * 31), step: step)
            end(rig.chat, id: "r\(n)")
            await pause(0.8)
            mark("open \(n)")
            rig.vm.open(on: .chats, automatic: true)
            await pause(3)
            rig.vm.close()
            await pause(1)
            rig.vm.open(on: .chats)
            await pause(1)
        }
        assertNoFeedback(try warnings(since: start), name)
    }

    func testAReplyThatFinishedWhileCollapsedOpensWithoutFeedback() async throws {
        let rig = try await makeRig()
        defer { finish(rig) }
        try await turns(rig, name: "whole reply")
    }

    func testAStreamedReplyFinishingFeedsNothingBackIntoLayout() async throws {
        let rig = try await makeRig()
        defer { finish(rig) }
        try await turns(rig, name: "streamed reply", step: 6)
    }

    func testAToolTurnFeedsNothingBackIntoLayout() async throws {
        let rig = try await makeRig()
        defer { finish(rig) }
        try await turns(rig, name: "tool turns", tools: true, words: 20)
    }

    func testAChatScrolledAwayFromTheLatestIsBackAtItWhenTheNextReplyOpens() async throws {
        let rig = try await makeRig(turns: 8, words: 80)
        defer { finish(rig) }
        let host = try XCTUnwrap(rig.window.contentView)
        let scroll = try XCTUnwrap(transcript(in: host))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        await pause(0.6)
        let before = scroll.contentView.bounds.minY
        await send(rig.chat, id: "1")
        await pause(0.6)
        await stream(rig.chat, id: "r1", text: Self.words(40))
        end(rig.chat, id: "r1")
        await pause(0.8)
        rig.vm.open(on: .chats, automatic: true)
        await pause(2.5)
        let document = try XCTUnwrap(scroll.documentView).frame
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, before + 100, "the transcript left the old turns behind")
        XCTAssertEqual(scroll.contentView.bounds.maxY, document.maxY, accuracy: 24, "and sits at the latest reply")
    }

    @Observable @MainActor final class Visibility { var hidden = false }

    private struct EdgeProbe: View {
        let visibility: Visibility
        var body: some View {
            ScrollView { Color.red.frame(height: 2000) }
                .rickScrollEdges()
                .environment(\.rickContentHidden, visibility.hidden)
                .frame(width: 200, height: 200)
        }
    }

    func testScrollEdgesFadeAgainAfterTheContentWasHidden() async throws {
        let visibility = Visibility()
        let host = NSHostingView(rootView: EdgeProbe(visibility: visibility))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        await pause(0.5)
        let scroll = try XCTUnwrap(transcript(in: host))
        func topAlpha() -> CGFloat {
            host.layoutSubtreeIfNeeded()
            let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep.colorAt(x: 100, y: 1)?.alphaComponent ?? 1
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 500))
        scroll.reflectScrolledClipView(scroll.contentView)
        await pause(0.5)
        XCTAssertLessThan(topAlpha(), 0.5, "content scrolled under the top edge fades out there")
        visibility.hidden = true
        await pause(0.5)
        XCTAssertGreaterThan(topAlpha(), 0.5, "out of sight the edges are not tracked")
        visibility.hidden = false
        await pause(0.5)
        XCTAssertLessThan(topAlpha(), 0.5, "and fades again once shown")
    }
}
