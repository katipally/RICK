import Foundation
import Testing
import RCore

@Suite struct EventTests {
    @Test func anEnvelopeKeepsItsSequenceAndEvent() throws {
        let envelope = EventEnvelope(seq: 42, taskID: "t1", turnID: nil, at: Date(timeIntervalSince1970: 0), event: .approvalResolved(id: "a_1", decision: .deny, by: .cli))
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

    @Test func aCutReplyKeepsOnlyWhatWasShownOfItsOpenText() {
        var reply = Reply()
        reply.apply(.textSnapshot(text: "One two three four"))
        let first = reply.cut(toShown: [0: "One two "])
        #expect(first)
        #expect(reply.text == "One two ")
        let again = reply.cut(toShown: [0: "One two "])
        #expect(!again)
        let all = reply.cut(toShown: [0: ""])
        #expect(all)
        #expect(reply.parts.isEmpty)
    }

    @Test func aCutKeepsTextBeforeAToolAndDropsAnUnshownSegmentAfterIt() {
        var reply = Reply()
        reply.apply(.textSnapshot(text: "Looking."))
        reply.apply(.toolStarted(name: "files.read", id: "c1", argument: "a.txt"))
        reply.apply(.textSnapshot(text: "Looking. Found it."))
        let cut = reply.cut(toShown: [0: "Looking."])
        #expect(cut)
        #expect(reply.parts.count == 2)
        let again = reply.cut(toShown: [0: "Looking."])
        #expect(!again)
    }

    @Test func aCutTruncatesEveryTextPartToWhatWasShownOfItEvenWhenTheLastPartIsATool() {
        var reply = Reply()
        reply.apply(.textSnapshot(text: "One two three."))
        reply.apply(.toolStarted(name: "files.read", id: "c1", argument: "a.txt"))
        reply.apply(.textSnapshot(text: "One two three. Four five six."))
        reply.apply(.toolStarted(name: "files.read", id: "c2", argument: "b.txt"))
        let cut = reply.cut(toShown: [0: "One two ", 2: " Four "])
        #expect(cut)
        #expect(reply.text == "One two  Four ")
        #expect(reply.parts.count == 4)
        if case .tool(let step) = reply.parts.last { #expect(step.id == "c2") } else { Issue.record("the last tool step went") }
    }

    @Test func aCutDropsTextPartsThatWereNeverShownAndKeepsOnesShownInFull() {
        var reply = Reply()
        reply.apply(.textSnapshot(text: "Seen."))
        reply.apply(.toolStarted(name: "files.read", id: "c1", argument: "a.txt"))
        reply.apply(.textSnapshot(text: "Seen. Not yet."))
        reply.apply(.toolStarted(name: "files.read", id: "c2", argument: "b.txt"))
        reply.apply(.textSnapshot(text: "Seen. Not yet. Never."))
        let cut = reply.cut(toShown: [0: "Seen.", 2: ""])
        #expect(cut)
        #expect(reply.text == "Seen.")
        #expect(reply.parts.count == 3)
    }

    @Test func aSnapshotEndingBeforeTheOpenSegmentRemovesIt() {
        var reply = Reply()
        reply.apply(.textSnapshot(text: "Looking."))
        reply.apply(.toolStarted(name: "files.read", id: "c1", argument: "a.txt"))
        reply.apply(.textSnapshot(text: "Looking. Found it."))
        reply.apply(.textSnapshot(text: "Looking."))
        #expect(reply.text == "Looking.")
        #expect(reply.parts.count == 2)
    }
}
