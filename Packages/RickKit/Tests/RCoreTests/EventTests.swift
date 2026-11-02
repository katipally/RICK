import Foundation
import Testing
import RCore

@Suite struct EventTests {
    @Test func anEnvelopeKeepsItsSequenceAndEvent() throws {
        let envelope = EventEnvelope(seq: 42, taskID: "t1", turnID: nil, at: Date(timeIntervalSince1970: 0), event: .approvalResolved(id: "a_1", decision: .deny, by: .phone("ab12")))
        let back = try EventEnvelope.decoder.decode(EventEnvelope.self, from: EventEnvelope.encoder.encode(envelope))
        #expect(back == envelope)
    }

    @Test func aReplyFoldsEventsIntoTextAndToolSteps() {
        var reply = Reply()
        reply.apply(.textSnapshot(text: "Looking"))
        reply.apply(.toolStarted(name: "files.read", id: "c1", argument: "a.txt"))
        reply.apply(.toolFinished(name: "files.read", id: "c1", status: .done, result: "ok", ms: 5))
        reply.apply(.textSnapshot(text: "Looking. Done."))
        #expect(reply.parts.count == 3)
    }
}
