import Foundation
import RCore
import Testing
@testable import RChat

@Suite struct ReplyTagsTests {
    /// The reply fed whole, as one final snapshot.
    private func parse(_ raw: String) -> (text: String, cues: [ReplyCue]) {
        var tags = ReplyTags()
        return tags.accept(snapshot: raw, final: true)
    }

    /// The reply fed `step` characters at a time as cumulative snapshots, as a model streams it.
    private func stream(_ raw: String, step: Int = 1) -> (text: String, cues: [ReplyCue]) {
        var tags = ReplyTags(), cues: [ReplyCue] = []
        var end = raw.startIndex
        while end < raw.endIndex {
            end = raw.index(end, offsetBy: step, limitedBy: raw.endIndex) ?? raw.endIndex
            cues += tags.accept(snapshot: String(raw[..<end]), final: false).cues
        }
        let out = tags.accept(snapshot: raw, final: true)
        return (out.text, cues + out.cues)
    }

    @Test func everyFormBecomesACueAndLeavesTheTextClean() {
        let cases: [(String, ReplyCue)] = [
            ("[point:12]", ReplyCue(action: .point, target: .control(12), at: 5)),
            ("[point:text:Export]", ReplyCue(action: .point, target: .text("Export"), at: 5)),
            ("[point:@640,360]", ReplyCue(action: .point, target: .pixel(x: 640, y: 360, display: nil), at: 5)),
            ("[point:@640.5,360,d2]", ReplyCue(action: .point, target: .pixel(x: 640.5, y: 360, display: 2), at: 5)),
            ("[point:12|the Export button]", ReplyCue(action: .point, target: .control(12), note: "the Export button", at: 5)),
            ("[ink:arrow:3]", ReplyCue(action: .ink, mark: .arrow, target: .control(3), at: 5)),
            ("[ink:box:text:Save As: now|here]", ReplyCue(action: .ink, mark: .box, target: .text("Save As: now"), note: "here", at: 5)),
            ("[ink:circle:@10,20,d1]", ReplyCue(action: .ink, mark: .circle, target: .pixel(x: 10, y: 20, display: 1), at: 5)),
            ("[ink:underline:7]", ReplyCue(action: .ink, mark: .underline, target: .control(7), at: 5)),
            ("[clear]", ReplyCue(action: .clear, at: 5)),
        ]
        for (tag, cue) in cases {
            let out = parse("Click \(tag) now")
            #expect(out.text == "Click now", "\(tag)")
            #expect(out.cues == [cue], "\(tag)")
        }
    }

    @Test func aCueBelongsToTheSentenceBeforeIt() {
        let out = parse("It is here. [point:1] And then there. [point:2]\nLast one.[point:3] Done.")
        #expect(out.text == "It is here. And then there.\nLast one. Done.")
        #expect(out.cues.map(\.at) == [11, 27, 37])
        for cue in out.cues { #expect(out.text.utf8.prefix(cue.at).last.map { $0 != UInt8(ascii: " ") } == true) }
    }

    @Test func offsetsCountUTF8BytesOfTheCleanText() {
        let out = parse("日本語です 🙂 [point:4] ok")
        #expect(out.text == "日本語です 🙂 ok")
        #expect(out.cues.first?.at == "日本語です 🙂".utf8.count)
    }

    @Test func aRemovedTagTakesOneNeighboringSpaceOnly() {
        #expect(parse("A [point:1] B").text == "A B")
        #expect(parse("A [point:1]B").text == "A B")
        #expect(parse("A.[point:1] B").text == "A. B")
        #expect(parse("[point:1] B").text == "B")
        #expect(parse("A [point:1]").text == "A")
        #expect(parse("A [point:1]\nB").text == "A\nB")
        #expect(parse("A [point:1][point:2] B").text == "A B")
        #expect(parse("A [point:1], B").text == "A, B")
    }

    @Test func proseBracketsJSONAndLinksAreNeverTags() {
        for text in ["see [x] and [1,2] too", #"an array ["point:1"] here"#, "a [link](https://example.com/point:1) here", "[point] alone", "[clear up] later", "[ink] [pointer:1] [clearly]",
                     "nested [[point] fine", "a ] stray [ bracket", "[Point:1]", "[ point:1]", "[clear:1]"] {
            let out = parse(text)
            #expect(out.text == text, "\(text)")
            #expect(out.cues.isEmpty)
        }
    }

    @Test func aMalformedTagIsDroppedWithoutACue() {
        for tag in ["[point:]", "[point:abc]", "[point:@1]", "[point:@1,2,3]", "[point:@1,2,d0]", "[point:@-1,2]", "[point:@1e3,2]", "[point:@nan,2]", "[point:text:]", "[point:12|\(String(repeating: "n", count: 41))]",
                    "[ink:star:1]", "[ink:box]", "[ink:box:]", "[point:1234567]"] {
            let out = parse("Look \(tag) here")
            #expect(out.text == "Look here", "\(tag)")
            #expect(out.cues.isEmpty, "\(tag)")
        }
    }

    @Test func tagsInsideCodeAreText() {
        for text in ["Use `[point:1]` to point.", "```\n[point:1]\n```\nafter", "```swift\nlet a = [point:1]\n```", "``a [point:1] b``", "   ```\n[clear]\n```"] {
            let out = parse(text)
            #expect(out.text == text, "\(text)")
            #expect(out.cues.isEmpty, "\(text)")
        }
        let after = parse("```\n[point:1]\n```\nThen [point:2] here.")
        #expect(after.text == "```\n[point:1]\n```\nThen here.")
        #expect(after.cues == [ReplyCue(action: .point, target: .control(2), at: 22)])
        #expect(parse("`code` then [point:5] go").cues.count == 1)
        #expect(parse("one `unclosed\nnext [point:5] go").cues.count == 1)
    }

    @Test func tildeFencesHideTagsLikeBacktickFences() {
        for text in ["~~~\n[point:1]\n~~~\nafter", "~~~swift\nlet a = [point:1]\n~~~", "   ~~~\n[clear]\n~~~", "````\n~~~\n[point:1]\n~~~\n````", "~~~~\n```\n[point:1]\n```\n~~~~"] {
            let out = parse(text)
            #expect(out.text == text, "\(text)")
            #expect(out.cues.isEmpty, "\(text)")
        }
        let after = parse("~~~\n[point:1]\n~~~\nThen [point:2] here.")
        #expect(after.text == "~~~\n[point:1]\n~~~\nThen here.")
        #expect(after.cues == [ReplyCue(action: .point, target: .control(2), at: 22)])
        for text in ["about ~5 items [point:1] go", "a ~~ b [point:1] c", "x ~~~ y [point:1] z"] { #expect(parse(text).cues.count == 1, "\(text)") }
        #expect(stream("~~~\n[point:1]\n~~~\nThen [point:2] here.", step: 1).cues == after.cues)
    }

    @Test func aTagRightBeforeAParenthesisIsALinkAndStaysText() {
        for text in ["see [point:12](https://example.com) here", "[clear](x)", "[ink:box:3](y) done"] {
            let out = parse(text)
            #expect(out.text == text, "\(text)")
            #expect(out.cues.isEmpty, "\(text)")
            let streamed = stream(text, step: 1)
            #expect(streamed.text == text && streamed.cues.isEmpty, "streamed \(text)")
        }
        #expect(parse("Go [point:12] (see above)").cues.count == 1, "a space before the parenthesis makes it a tag")
    }

    @Test func aTagIsAtMost96BytesAndOneLine() {
        let fits = "[point:text:" + String(repeating: "a", count: 96 - 13) + "]"
        #expect(fits.utf8.count == 96)
        #expect(parse("x \(fits) y").cues.count == 1)
        let tooLong = "[point:text:" + String(repeating: "a", count: 96 - 12) + "]"
        #expect(parse("x \(tooLong) y").text == "x \(tooLong) y")
        #expect(parse("x \(tooLong) y").cues.isEmpty)
        let split = "x [point:text:one\ntwo] y"
        #expect(parse(split).text == split)
        #expect(parse(split).cues.isEmpty)
        #expect(parse("[point:text:" + String(repeating: "é", count: 40) + "]").cues.count == 1)
    }

    @Test func atMostEightCuesPerReply() {
        let out = parse((1...12).map { "Step \($0). [point:\($0)]" }.joined(separator: " "))
        #expect(out.cues.map(\.target) == (1...8).map { .control($0) })
        #expect(!out.text.contains("["))
    }

    @Test func streamingGivesTheSameResultAtAnyChunking() {
        let raw = "Open it. [point:text:Save As|here] Then `[x]` click [ink:box:12] and see [1,2]. 日本 [clear] Done [point:@5,6,d2]"
        let whole = parse(raw)
        #expect(whole.cues.count == 4)
        for step in [1, 2, 3, 7, 50] {
            let streamed = stream(raw, step: step)
            #expect(streamed.text == whole.text, "step \(step)")
            #expect(streamed.cues == whole.cues, "step \(step)")
        }
    }

    @Test func aTagStillBeingWrittenIsHeldBackAndReleasedWhenFinal() {
        var tags = ReplyTags()
        #expect(tags.accept(snapshot: "Click here [poi", final: false).text == "Click here ")
        #expect(tags.accept(snapshot: "Click here [point:12", final: false).text == "Click here ")
        let closed = tags.accept(snapshot: "Click here [point:12]", final: false)
        #expect(closed.text == "Click here " && closed.cues.isEmpty, "a closed tag waits for the next byte, which may open a link")
        let done = tags.accept(snapshot: "Click here [point:12] now", final: false)
        #expect(done.text == "Click here now")
        #expect(done.cues.count == 1)
        var last = ReplyTags()
        _ = last.accept(snapshot: "Click here [point:12]", final: false)
        #expect(last.accept(snapshot: "Click here [point:12]", final: true).cues.count == 1)
        var open = ReplyTags()
        #expect(open.accept(snapshot: "Cost is [point:", final: false).text == "Cost is ")
        #expect(open.accept(snapshot: "Cost is [point:", final: true).text == "Cost is [point:")
        var prose = ReplyTags()
        #expect(prose.accept(snapshot: "a [", final: false).text == "a ")
        #expect(prose.accept(snapshot: "a [x", final: false).text == "a [x")
    }

    @Test func aSnapshotThatDoesNotExtendTheLastScansAgainWithoutRepeatingCues() {
        var tags = ReplyTags()
        let first = tags.accept(snapshot: "One. [point:1] Two. [point:2] Three.", final: false)
        #expect(first.cues.count == 2)
        let shorter = tags.accept(snapshot: "One. [point:1] Two", final: false)
        #expect(shorter.text == "One. Two" && shorter.cues.isEmpty)
        let rewritten = tags.accept(snapshot: "Uno. [point:9] Dos. [point:8] Tres. [point:7] Fin", final: false)
        #expect(rewritten.text == "Uno. Dos. Tres. Fin")
        #expect(rewritten.cues.map(\.target) == [.control(7)])
        let same = tags.accept(snapshot: "Uno. [point:9] Dos. [point:8] Tres. [point:7] Fin", final: true)
        #expect(same.cues.isEmpty)
    }

    @Test func aTextWithoutTagsComesBackUntouched() {
        var tags = ReplyTags()
        for raw in ["", "Hello", "Hello world.", "Hello world.\nSTATUS: DONE"] { #expect(tags.accept(snapshot: raw, final: false).text == raw) }
    }

    @Test func aVeryLongReplyScansInLinearTime() {
        let sentence = "Press the button. [point:3] Then wait for it to finish, `[a]` and check [1,2] again. "
        let raw = String(repeating: sentence, count: 4_000)
        let clock = ContinuousClock()
        var cues = 0
        let time = clock.measure {
            var tags = ReplyTags()
            var end = raw.startIndex
            while end < raw.endIndex {
                end = raw.index(end, offsetBy: 400, limitedBy: raw.endIndex) ?? raw.endIndex
                cues += tags.accept(snapshot: String(raw[..<end]), final: false).cues.count
            }
        }
        #expect(cues == 8)
        #expect(time < .seconds(10))
    }
}
