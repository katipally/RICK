@testable import Rick
import RChat
import RCore
import XCTest

final class LatestReplyTests: XCTestCase {
    private func transcript(_ roles: [MessageRole]) -> [DisplayMessage] {
        roles.enumerated().map { DisplayMessage(id: "\($0.offset)", role: $0.element, reply: $0.element == .assistant ? Reply(text: "answer") : Reply()) }
    }

    private func start(_ messages: [DisplayMessage]) -> Int { LatestReply.start(in: messages) }

    func testEmptyTranscriptStartsAtZero() {
        XCTAssertEqual(start([]), 0)
    }

    func testTheLatestTurnStartsAtTheNewestUserMessage() {
        XCTAssertEqual(start(transcript([.user, .assistant, .user, .assistant])), 2)
    }

    func testAnUnansweredUserMessageIsTheWholeLatestTurn() {
        XCTAssertEqual(start(transcript([.user, .assistant, .user])), 2)
        XCTAssertEqual(start(transcript([.user])), 0)
    }

    func testTranscriptWithoutAUserMessageIsAllReply() {
        XCTAssertEqual(start(transcript([.assistant, .assistant])), 0)
    }

    func testEveryAssistantMessageAfterTheUserMessageIsPartOfTheTurn() {
        XCTAssertEqual(start(transcript([.user, .assistant, .assistant])), 0)
        XCTAssertEqual(start(transcript([.assistant, .user, .assistant, .assistant])), 1)
    }

    func testAStoppedReplyKeepsTheQuestionInTheTurnWhateverItShows() {
        let stopped = DisplayMessage(id: "1", role: .assistant, reply: Reply(blocks: [], end: .stopped))
        XCTAssertEqual(start([transcript([.user])[0], stopped]), 0)
        let partial = DisplayMessage(id: "1", role: .assistant, reply: Reply(blocks: [.text("partial")], end: .stopped))
        XCTAssertEqual(start([transcript([.user])[0], partial]), 0)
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
