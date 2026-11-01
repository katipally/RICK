@testable import Rick
import RChat
import XCTest

final class LatestReplyTests: XCTestCase {
    private func transcript(_ roles: [MessageRole]) -> [DisplayMessage] {
        roles.enumerated().map { DisplayMessage(id: "\($0.offset)", role: $0.element) }
    }

    func testEmptyTranscriptStartsAtZero() {
        XCTAssertEqual(LatestReply.start(in: [], working: false), 0)
        XCTAssertEqual(LatestReply.start(in: [], working: true), 0)
    }

    func testReplyStartsAfterTheNewestUserMessage() {
        let messages = transcript([.user, .assistant, .user, .assistant])
        XCTAssertEqual(LatestReply.start(in: messages, working: false), 3)
        XCTAssertEqual(LatestReply.start(in: messages, working: true), 3)
    }

    func testUserMessageStaysHiddenWhileTheReplyIsStillComing() {
        let messages = transcript([.user, .assistant, .user])
        XCTAssertEqual(LatestReply.start(in: messages, working: true), messages.count)
    }

    func testUnansweredUserMessageStaysVisibleWhenNothingIsRunning() {
        let messages = transcript([.user, .assistant, .user])
        XCTAssertEqual(LatestReply.start(in: messages, working: false), 2)
        XCTAssertEqual(LatestReply.start(in: transcript([.user]), working: false), 0)
    }

    func testTranscriptWithoutAUserMessageIsAllReply() {
        XCTAssertEqual(LatestReply.start(in: transcript([.assistant, .assistant]), working: false), 0)
    }

    func testEveryAssistantMessageAfterTheUserMessageIsPartOfTheReply() {
        XCTAssertEqual(LatestReply.start(in: transcript([.user, .assistant, .assistant]), working: false), 1)
    }
}
