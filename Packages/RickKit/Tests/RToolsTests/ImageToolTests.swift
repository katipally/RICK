import CryptoKit
import Foundation
import Testing
@testable import RChat
@testable import RTools

private struct FakeImages: ImageGenerating {
    var image = GeneratedImage(data: Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]), mediaType: "image/png")
    var failure: (any Error)?
    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage {
        if let failure { throw failure }
        return image
    }
}

@MainActor
struct ImageToolTests {
    private func tool(_ h: Harness, _ fake: FakeImages = FakeImages()) -> GenerateImageTool {
        GenerateImageTool(gate: h.gate, generator: fake, directory: h.root.appending(path: "attachments"))
    }

    @Test func aReadOnlyTurnRefusesToCreateAPictureAndSendsNothingToTheModel() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let directory = h.root.appending(path: "attachments")
        let quiet = GenerateImageTool(gate: ToolGate(approver: h.approver, trace: h.trace, readOnly: true), generator: FakeImages(failure: ChatError.invalidRequest("generator was called")), directory: directory)
        let reply = try await quiet.call(arguments: .init(prompt: "a fox", aspect: nil))
        #expect(reply.contains("nothing was changed") && !FileManager.default.fileExists(atPath: directory.path) && h.presenter.asked.isEmpty)
    }

    @Test func itSavesThePictureUnderTheAttachmentStoreNameAndTellsWhere() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeImages()
        let reply = try await tool(h, fake).call(arguments: .init(prompt: "a fox", aspect: nil))
        let name = SHA256.hash(data: fake.image.data).map { String(format: "%02x", $0) }.joined() + ".png"
        let file = h.root.appending(path: "attachments").appending(path: name)
        #expect(try Data(contentsOf: file) == fake.image.data && reply.contains(file.path) && reply.contains("image/png") && h.presenter.asked.isEmpty)
    }

    @Test func theSavedPictureIsShownInTheChatUnderItsStoredNameAndPrompt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let fake = FakeImages()
        _ = try await tool(h, fake).call(arguments: .init(prompt: "a fox", aspect: nil))
        let name = SHA256.hash(data: fake.image.data).map { String(format: "%02x", $0) }.joined() + ".png"
        let shown = h.log.all.compactMap { event -> ImageSource? in if case .child(.image(let source)) = event { source } else { nil } }
        #expect(shown == [ImageSource(mediaType: "image/png", file: name, name: "a fox")])
    }

    @Test func aFailureIsATracedFailureAndSavesNothing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let broken = tool(h, FakeImages(failure: ChatError.unavailable("Image Playground is not ready.")))
        let reply = try await broken.call(arguments: .init(prompt: "a fox", aspect: .portrait))
        #expect(reply.contains("Image Playground is not ready."))
        #expect(!h.log.all.contains { if case .child(.image) = $0 { true } else { false } })
        #expect(!FileManager.default.fileExists(atPath: h.root.appending(path: "attachments").path))
    }

    @Test func anEmptyPromptIsRefused() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let reply = try await tool(h).call(arguments: .init(prompt: "  ", aspect: nil))
        #expect(reply.contains("Provide prompt") && !FileManager.default.fileExists(atPath: h.root.appending(path: "attachments").path))
    }

    @Test func theToolIsOfferedOnlyWhenAGeneratorIsConfigured() {
        let h = Harness()
        defer { h.cleanUp() }
        let off = RickTools.images(generator: nil, directory: h.root, approver: h.approver, trace: h.trace)
        let on = RickTools.images(generator: FakeImages(), directory: h.root, approver: h.approver, trace: h.trace)
        #expect(off.isEmpty && on.map(\.name) == ["generate_image"])
    }
}
