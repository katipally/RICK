import Foundation
import Testing
@testable import RChat
import RHome

struct LearnerProtocolTests {
    @Test func pipeLinesReadEveryVerbAndTheirOptionalFields() {
        let ops = LearnerProtocol.parse("""
            ADD | preference | 2 | "I like short replies please" | The user prefers short replies. | until=2027-01-01
            UPDATE | f1 | 3 | "Max turned 5 today" | The user's dog Max is 5 years old.
            MERGE | f2 | f3 | The user has a dog named Rex.
            ARCHIVE | f4 | contradicted
            LESSON | 1 | "use my Home calendar" | Ask which calendar first. | "added it to Work" | replaces=l1
            """)
        #expect(ops.map(\.kind) == [.add, .update, .merge, .archive, .lesson])
        #expect(ops[0].message == 2 && ops[0].quote == "I like short replies please" && ops[0].text == "The user prefers short replies." && ops[0].factKind == .preference && ops[0].until == "2027-01-01")
        #expect(ops[1].target == "f1" && ops[1].message == 3)
        #expect(ops[2].target == "f2" && ops[2].other == "f3")
        #expect(ops[3].target == "f4" && ops[3].reason == .contradicted && ops[3].message == -1)
        #expect(ops[4].did == "added it to Work" && ops[4].target == "l1")
    }

    @Test func bulletsNumbersCurlyQuotesAndALowercaseVerbWithAColonStillRead() {
        let ops = LearnerProtocol.parse("""
            Here are the changes:
            - add: | fact | m1 | “my bike is named Comet” | The user has a bike named Comet.
            2) Update | f9 | #4 | 'it is blue now' | The user's door is blue.
            """)
        #expect(ops.count == 2)
        #expect(ops[0].kind == .add && ops[0].message == 1 && ops[0].quote == "my bike is named Comet")
        #expect(ops[1].kind == .update && ops[1].message == 4 && ops[1].target == "f9" && ops[1].quote == "it is blue now")
    }

    @Test func jsonInACodeFenceReads() {
        let ops = LearnerProtocol.parse("""
            ```json
            {"ops": [{"op": "add", "m": 1, "quote": "we fly to Oslo in May", "text": "The user flies to Oslo in May.", "kind": "plan", "on": "2027-05-01"}]}
            ```
            """)
        #expect(ops.count == 1 && ops[0].kind == .add && ops[0].factKind == .plan && ops[0].on == "2027-05-01" && ops[0].message == 1)
    }

    @Test func noneIsAnEmptyAnswerAndGarbageIsNoAnswer() {
        #expect(LearnerProtocol.parse("NONE").isEmpty && LearnerProtocol.read("NONE.") == [])
        #expect(LearnerProtocol.parse("Sure! The user seems nice.").isEmpty && LearnerProtocol.read("Sure! The user seems nice.") == nil)
        #expect(LearnerProtocol.parse("").isEmpty && LearnerProtocol.read("") == nil)
        #expect(LearnerProtocol.read("ADD | fact") == nil, "a line too short for its verb is not an answer")
    }
}
