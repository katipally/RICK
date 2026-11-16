@testable import Rick
import AppKit
import RChat
import RHome
import RStore
import SwiftUI
import XCTest

@MainActor
final class SuggestionCardTests: XCTestCase {
    private func resolve(_ edit: (inout PillState.Inputs) -> Void = { _ in }) -> PillState {
        var input = PillState.Inputs()
        edit(&input)
        return PillState.resolve(input)
    }

    private func makeChat() throws -> ChatStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-suggestion-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
    }

    private func urgent(_ id: String = "s1", title: String = "Reply to Sam?", detail: String? = "Sam asked about Friday.", card: SuggestionCard? = nil) -> Suggestion {
        Suggestion(id: id, kind: .promise, urgency: .urgent, confidence: 1, title: title, detail: detail,
                   actions: [.init(id: "yes", label: "Yes", role: .primary), .init(id: "later", label: "Later")], card: card)
    }

    // MARK: - Which state wins

    func testASuggestionTakesOnlyThePillThatWouldBeTheComposer() {
        XCTAssertEqual(resolve { $0.suggestion = .compact }, .suggestion)
        XCTAssertEqual(resolve { $0.suggestion = .card }, .suggestionCard)
        XCTAssertEqual(resolve(), .composer, "nothing waiting")
        XCTAssertEqual(resolve { $0.suggestion = .compact; $0.approval = true }, .approval)
        XCTAssertEqual(resolve { $0.suggestion = .compact; $0.question = true }, .question)
        XCTAssertEqual(resolve { $0.suggestion = .compact; $0.meeting = .prompt }, .meetingPrompt)
        XCTAssertEqual(resolve { $0.suggestion = .card; $0.responding = true }, .thinking, "a running reply keeps the pill")
        XCTAssertEqual(resolve { $0.suggestion = .card; $0.voice = .listening }, .listening(stop: false))
        XCTAssertEqual(resolve { $0.suggestion = .card; $0.failed = true }, .failure)
        XCTAssertEqual(resolve { $0.suggestion = .card; $0.tab = .settings }, .hidden, "the card shows on Chat only")
    }

    func testOnlyTheCardIsACardAndBothFloatUnderAClosedNotch() {
        XCTAssertTrue(PillState.suggestionCard.isCard)
        XCTAssertFalse(PillState.suggestion.isCard)
        XCTAssertTrue(PillState.suggestion.floatsWhenClosed && PillState.suggestionCard.floatsWhenClosed)
        XCTAssertEqual(ClosedPill.floating(.suggestion, closed: true, handle: false, voiceHere: false, otherOpen: false), .suggestion)
        XCTAssertNil(ClosedPill.floating(.suggestion, closed: true, handle: true, voiceHere: false, otherOpen: false), "the compact handle floats nothing; it pulses instead")
        XCTAssertEqual(PillState.suggestion.spoken(detail: "Reply to Sam?"), "Reply to Sam?")
        XCTAssertNotNil(PillState.suggestion.spoken())
        XCTAssertNil(PillState.suggestionCard.spoken(), "the card's own controls speak")
    }

    func testTheCardSpansTheComposerAndTheCompactPillHugsItsTitle() {
        let card = PillFit.size(.suggestionCard, ideal: CGSize(width: 300, height: 400), fieldHeight: 40, maxWidth: 504, maxHeight: 220)
        XCTAssertEqual(card.width, 504)
        XCTAssertEqual(card.height, 220, "capped to the room the canvas leaves")
        let pill = PillFit.size(.suggestion, ideal: CGSize(width: 900, height: 36), fieldHeight: 40, maxWidth: 504, maxHeight: 220)
        XCTAssertEqual(pill.width, 504, "a long title never grows past the composer")
        XCTAssertEqual(PillFit.size(.suggestion, ideal: CGSize(width: 180, height: 36), fieldHeight: 40, maxWidth: 504, maxHeight: 220).width, 180)
    }

    // MARK: - Content

    private func fitted(_ state: PillState, _ chat: ChatStore, width: CGFloat = 504) -> CGSize {
        NSHostingView(rootView: PillContent(state: state, chat: chat, voice: nil, width: width, sizing: true).fixedSize(horizontal: !state.isCard, vertical: true)).fittingSize
    }

    func testTheCompactPillGrowsWithTheTitleAndCountsWhatWaits() throws {
        let chat = try makeChat()
        let proactive = chat.core.proactive
        proactive.submit(urgent("a", title: "Hi"))
        let short = fitted(.suggestion, chat).width
        proactive.withdraw(id: "a")
        proactive.submit(urgent("b", title: "Send Alex the signed contract before the end of today"))
        let long = fitted(.suggestion, chat).width
        XCTAssertGreaterThan(long, short + 100)
        proactive.submit(urgent("c", title: "Another"))
        XCTAssertEqual(proactive.more, 1)
        XCTAssertGreaterThan(fitted(.suggestion, chat).width, long - 1, "the count takes room too")
    }

    func testTheCardGrowsWithItsTextAndWithARichBrief() throws {
        let chat = try makeChat()
        let proactive = chat.core.proactive
        proactive.submit(urgent("a", detail: "Short."))
        let short = fitted(.suggestionCard, chat).height
        proactive.withdraw(id: "a")
        proactive.submit(urgent("b", detail: String(repeating: "A long line of detail that wraps. ", count: 20)))
        XCTAssertGreaterThan(fitted(.suggestionCard, chat).height, short + 100)
        proactive.withdraw(id: "b")
        let rows = (1...6).map { SuggestionCard.Row(id: "r\($0)", title: "Item \($0)", detail: "About item \($0)", symbol: "calendar", actions: [.init(id: "open\($0)", label: "Open", keepsOpen: true)]) }
        proactive.submit(urgent("c", detail: nil, card: SuggestionCard(sections: [.init(id: "a", title: "Today", rows: rows), .init(id: "b", title: "Later", rows: rows)])))
        XCTAssertGreaterThan(fitted(.suggestionCard, chat).height, short + 300)
    }

    func testTheCardKeepsItsButtonsOnScreenWhenTheRoomIsShort() async throws {
        let chat = try makeChat()
        chat.core.proactive.submit(urgent(detail: (1...40).map { "line \($0) of a long detail" }.joined(separator: "\n")))
        let room: CGFloat = 170
        let host = NSHostingView(rootView: ZStack { SuggestionCardView(center: chat.core.proactive).buttonStyle(.rick()) }
            .frame(width: 504, height: room).clipped().background(Color.black).environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: 504, height: room)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / 504
        func lit(_ x: ClosedRange<CGFloat>, _ y: ClosedRange<CGFloat>) -> Int {
            var count = 0
            for px in Int(x.lowerBound * scale)...Int(x.upperBound * scale) {
                for py in Int(y.lowerBound * scale)...Int(y.upperBound * scale) {
                    if let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB), (color.redComponent + color.greenComponent + color.blueComponent) / 3 > 0.2 { count += 1 }
                }
            }
            return count
        }
        XCTAssertGreaterThan(lit(300...500, 135...165), 100, "Not now and Never for this stay whole at the bottom")
        XCTAssertGreaterThan(lit(400...500, 95...130), 60, "the producer's own buttons sit above them")
    }

    // MARK: - Wiring

    func testTheCoreOwnsOneCenterThatFollowsTheSavedSettingsAndTheMasterSwitch() throws {
        let chat = try makeChat()
        let core = chat.core, proactive = core.proactive
        proactive.submit(urgent())
        XCTAssertEqual(proactive.current?.id, "s1")
        try core.setProactive { $0.reminders = false }
        let reminder = proactive.submit(Suggestion(id: "r", kind: .reminder, title: "Reminder"))
        XCTAssertEqual("\(reminder.outcome)/\(reminder.reason)", "silent/source")
        try core.setProactive { $0.enabled = false }
        XCTAssertNil(proactive.current, "the master switch clears what is showing at once")
        let off = proactive.submit(urgent("s2"))
        XCTAssertEqual("\(off.outcome)/\(off.reason)", "silent/off")
        let saved = try String(contentsOf: core.home.settings, encoding: .utf8)
        XCTAssertTrue(saved.contains("\"proactive\"") && saved.contains("\"enabled\" : false"), saved)
    }

    func testTheNotificationFallbackAndTheCenterStartQuiet() throws {
        let chat = try makeChat()
        XCTAssertNil(chat.core.proactive.current)
        XCTAssertEqual(chat.core.proactive.more, 0)
        XCTAssertTrue(chat.core.proactive.briefQueue.isEmpty)
        var notified: [String] = []
        chat.core.proactive.onNotify = { notified.append($0.id) }
        chat.core.proactive.submit(urgent())
        XCTAssertEqual(notified, ["s1"], "an urgent item asks for its banner; the notifier checks permission itself")
    }
}
