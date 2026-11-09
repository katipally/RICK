@testable import Rick
import AppKit
import Foundation
import RChat
import RHome
import RStore
import XCTest

@MainActor
final class FrameAttachmentTests: XCTestCase {
    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-frame-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    private func picture(width: Int = 3_000, height: Int = 1_800) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func frame(id: Int64 = 42, image: CGImage? = nil, stored: Bool = true, allowed: Bool = true) -> FrameAttachment.Source {
        FrameAttachment.Source(id: id, time: Date(timeIntervalSince1970: 1_800_000_000), app: "Safari", image: image, stored: stored, allowed: allowed)
    }

    private func plan(_ source: FrameAttachment.Source, draft: [ComposerSegment] = [], canAttach: Bool = true, leavesMac: Bool = false, cloudAccess: Bool = false) -> FrameAttachment.Plan {
        FrameAttachment.plan(source, draft: draft, canAttach: canAttach, leavesMac: leavesMac, cloudAccess: cloudAccess) { AttachmentLoader.loadImage(NSImage(cgImage: $0, size: .zero), filename: $1) }
    }

    func testAFrameBecomesAChipTaggedWithItsIdAndShrunkForTheModel() throws {
        guard case .attach(let attachment, let line) = plan(frame(image: picture())) else { return XCTFail("expected a chip") }
        let source = try XCTUnwrap(attachment.image)
        XCTAssertEqual(source.timelineFrame, 42)
        XCTAssertTrue(attachment.filename.hasPrefix("Safari"))
        XCTAssertTrue(line.contains("frame 42") && line.contains("Safari"))
        let data = try XCTUnwrap(Data(base64Encoded: source.base64Data))
        let decoded = try XCTUnwrap(NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertLessThanOrEqual(max(decoded.width, decoded.height), Int(AttachmentLoader.maxImageDimension), "a large display is downscaled")
    }

    func testAMissingImageFallsBackToTheTextAndSaysWhy() {
        guard case .textOnly(let line, let note) = plan(frame(image: nil, stored: false)) else { return XCTFail("expected text only") }
        XCTAssertTrue(line.contains("42"))
        XCTAssertTrue(note.contains("no longer stored"))
        guard case .textOnly(_, let unreadable) = plan(frame(image: nil, stored: true)) else { return XCTFail("expected text only") }
        XCTAssertFalse(unreadable.contains("no longer stored"))
    }

    func testAHiddenFrameAttachesNothingAndPointsAtNothing() {
        XCTAssertEqual(plan(frame(image: picture(), allowed: false)), .textOnly(line: "", note: "This screen is private, so Rick won’t attach it."))
    }

    func testAChatThatCannotSendTheFrameKeepsTheImageOut() {
        guard case .textOnly(_, let note) = plan(frame(image: picture()), leavesMac: true, cloudAccess: false) else { return XCTFail("expected text only") }
        XCTAssertTrue(note.contains("stay on this Mac"))
        guard case .attach = plan(frame(image: picture()), leavesMac: true, cloudAccess: true) else { return XCTFail("the send-time question covers this") }
        guard case .textOnly = plan(frame(image: picture()), canAttach: false) else { return XCTFail("no chip joins a reply in progress") }
    }

    func testClickingTwiceDoesNotStackChipsOrLines() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.ask(about: frame(image: picture()))
        chat.ask(about: frame(image: picture()))
        XCTAssertEqual(chat.attachments.count, 1)
        XCTAssertEqual(chat.attachments.first?.image?.timelineFrame, 42)
        XCTAssertEqual(chat.input.components(separatedBy: "About this screen").count, 2)
        chat.ask(about: frame(id: 43, image: picture()))
        XCTAssertEqual(chat.attachments.count, 2, "another frame is another chip")

        chat.draft = []
        chat.ask(about: frame(image: nil, stored: false))
        chat.ask(about: frame(image: nil, stored: false))
        XCTAssertEqual(chat.input.components(separatedBy: "Open frame 42").count, 2)
        XCTAssertTrue(chat.attachments.isEmpty)
        XCTAssertNotNil(chat.errorText)
    }

    func testALeftoverTextOnlyLineDoesNotBlockTheChip() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.ask(about: frame(image: nil, stored: false))
        chat.ask(about: frame(image: picture()))
        XCTAssertEqual(chat.attachments.count, 1)
    }

    func testAnAttachedFrameReachesTheModelAsAnImageBlock() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.ask(about: frame(image: picture()))
        let blocks = ComposerSegment.blocks(from: chat.draft)
        let images = blocks.compactMap { block -> ImageSource? in if case .image(let source) = block { source } else { nil } }
        XCTAssertEqual(images.map(\.timelineFrame), [42])
    }

    func testTheCloudRuleIsTheTimelineToolsRule() {
        XCTAssertEqual(FrameAttachment.gate(frames: [], offMac: ["X"], cloudAccess: true), .allow)
        XCTAssertEqual(FrameAttachment.gate(frames: [1], offMac: [], cloudAccess: false), .allow, "on this Mac nothing is asked")
        XCTAssertEqual(FrameAttachment.gate(frames: [1], offMac: ["Apple Private Cloud Compute"], cloudAccess: false), .withhold)
        XCTAssertEqual(FrameAttachment.gate(frames: [1], offMac: ["Apple Private Cloud Compute"], cloudAccess: true), .ask("Send Time Travel frame 1, its screenshot, to Apple Private Cloud Compute?"))
        guard case .ask(let many) = FrameAttachment.gate(frames: [1, 2], offMac: ["A", "B"], cloudAccess: true) else { return XCTFail("expected a question") }
        XCTAssertTrue(many.contains("2") && many.contains("A or B"))
    }

    func testOnlyTaggedPicturesAreWithheldAndEachFrameIsCountedOnce() {
        let tagged = ImageSource(mediaType: "image/jpeg", base64Data: "aGk=", timelineFrame: 5)
        let own = ImageSource(mediaType: "image/jpeg", base64Data: "aGk=")
        let messages = [NeutralMessage.user("a", images: [tagged, own]), NeutralMessage.user("b", images: [tagged])]
        XCTAssertEqual(FrameAttachment.frames(in: messages), [5])
        let kept = FrameAttachment.withheld(messages)
        XCTAssertEqual(kept[0].content.count, 3)
        XCTAssertEqual(kept[0].content[2], .image(own))
        XCTAssertTrue(FrameAttachment.frames(in: kept).isEmpty)
        XCTAssertFalse(kept.flatMap(\.content).contains(.image(tagged)))
    }
}
