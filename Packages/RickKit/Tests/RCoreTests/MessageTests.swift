import Foundation
import Testing
import RCore

@Suite struct MessageTests {
    private func roundTrip(_ blocks: [ContentBlock]) throws -> [ContentBlock] {
        try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode(blocks))
    }

    @Test func aMentionKeepsItsPlaceAmongTheBlocks() throws {
        let blocks: [ContentBlock] = [
            .text("compare"), .image(ImageSource(mediaType: "image/png", file: "a.png", name: "shot.png")), .text("with"),
            .mention(Mention(kind: .app, name: "Slack", text: "Use the Slack app")), .text("now")
        ]
        #expect(try roundTrip(blocks) == blocks)
        for kind in [Mention.Kind.file, .app, .skill, .person, .photo, .window] {
            let mention = ContentBlock.mention(Mention(kind: kind, name: "n", text: "t"))
            #expect(try roundTrip([mention]) == [mention])
        }
    }

    @Test func aTimelineFrameTagSurvivesSavingAndIsAbsentFromOldRows() throws {
        let tagged = ImageSource(mediaType: "image/jpeg", base64Data: "aGk=", name: "Safari", timelineFrame: 42)
        #expect(try JSONDecoder().decode(ImageSource.self, from: JSONEncoder().encode(tagged)) == tagged)
        let plain = ImageSource(mediaType: "image/jpeg", base64Data: "aGk=")
        #expect(plain.timelineFrame == nil)
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("timelineFrame"))
    }

    @Test func anImageNameIsOptionalAndOldRowsStillDecode() throws {
        let old = Data(#"{"mediaType":"image/png","base64Data":"aGk="}"#.utf8)
        let decoded = try JSONDecoder().decode(ImageSource.self, from: old)
        #expect(decoded.name == nil && decoded.base64Data == "aGk=")
        let named = ImageSource(mediaType: "image/png", base64Data: "aGk=", name: "a.png")
        #expect(try JSONDecoder().decode(ImageSource.self, from: JSONEncoder().encode(named)) == named)
        #expect(!String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("name"))
    }

    @Test func typedWordsKeepMentionsAndSkipAttachedFiles() {
        let blocks: [ContentBlock] = [.text("hey"), .text("Attached file: n.txt\nclick it"), .mention(Mention(kind: .skill, name: "plan", text: "$plan")), .text("now")]
        #expect(blocks.typedWords == "hey\n$plan\nnow")
    }

    @Test func attachedFileBlocksSplitAtTheFirstLine() {
        #expect(AttachedFile.split(AttachedFile.block(name: "a b.md", text: "x\ny"))?.name == "a b.md")
        #expect(AttachedFile.split(AttachedFile.block(name: "a b.md", text: "x\ny"))?.text == "x\ny")
        #expect(AttachedFile.split("Attached file: empty.txt")?.text == "")
        #expect(AttachedFile.split("hello") == nil)
    }
}
