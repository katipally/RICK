@testable import Rick
import RChat
import RCore
import XCTest

final class LatestReplyTests: XCTestCase {
    private func transcript(_ roles: [MessageRole]) -> [DisplayMessage] {
        roles.enumerated().map { DisplayMessage(id: "\($0.offset)", role: $0.element, reply: $0.element == .assistant ? Reply(text: "answer") : Reply()) }
    }

    private func start(_ messages: [DisplayMessage], working: Bool) -> Int { LatestReply.start(in: messages, working: working, details: false) }

    func testEmptyTranscriptStartsAtZero() {
        XCTAssertEqual(start([], working: false), 0)
        XCTAssertEqual(start([], working: true), 0)
    }

    func testReplyStartsAfterTheNewestUserMessage() {
        let messages = transcript([.user, .assistant, .user, .assistant])
        XCTAssertEqual(start(messages, working: false), 3)
        XCTAssertEqual(start(messages, working: true), 3)
    }

    func testUserMessageStaysHiddenWhileTheReplyIsStillComing() {
        let messages = transcript([.user, .assistant, .user])
        XCTAssertEqual(start(messages, working: true), messages.count)
    }

    func testUnansweredUserMessageStaysVisibleWhenNothingIsRunning() {
        let messages = transcript([.user, .assistant, .user])
        XCTAssertEqual(start(messages, working: false), 2)
        XCTAssertEqual(start(transcript([.user]), working: false), 0)
    }

    func testTranscriptWithoutAUserMessageIsAllReply() {
        XCTAssertEqual(start(transcript([.assistant, .assistant]), working: false), 0)
    }

    func testEveryAssistantMessageAfterTheUserMessageIsPartOfTheReply() {
        XCTAssertEqual(start(transcript([.user, .assistant, .assistant]), working: false), 1)
    }

    func testStoppedReplyWithNothingShownKeepsTheQuestionInTheTurn() {
        let stopped = DisplayMessage(id: "1", role: .assistant, reply: Reply(blocks: [], end: .stopped))
        let messages = [transcript([.user])[0], stopped]
        XCTAssertEqual(start(messages, working: false), 0)
        XCTAssertEqual(start(messages, working: true), 1)
    }

    func testReplyWithAnswerLetsTheQuestionScrollAboveIt() {
        let stopped = DisplayMessage(id: "1", role: .assistant, reply: Reply(blocks: [.text("partial")], end: .stopped))
        XCTAssertEqual(start([transcript([.user])[0], stopped], working: false), 1)
    }

    func testStoppedNoteCountsToolStepsAndAgreesWithTheirNumber() {
        let step = ReplyPart.tool(ToolStep(name: "files", status: .done))
        XCTAssertEqual(LatestReply.steps(in: [.text("a")]), 0)
        XCTAssertEqual(LatestReply.steps(in: [step, .text("a"), step]), 2)
        let failed = ReplyPart.tool(ToolStep(name: "shell", status: .failed, result: "exit 1"))
        let running = ReplyPart.tool(ToolStep(name: "files", status: .running))
        let cancelled = ReplyPart.tool(ToolStep(name: "files", status: .cancelled, result: "Stopped"))
        XCTAssertEqual(LatestReply.steps(in: [step, failed, running, cancelled, running]), 2)
        XCTAssertEqual(LatestReply.steps(in: [running, cancelled]), 0)
        func note(_ count: Int) -> String { String(localized: "Stopped after \(count) steps") }
        XCTAssertEqual(note(1), "Stopped after 1 step")
        XCTAssertEqual(note(3), "Stopped after 3 steps")
    }
}
