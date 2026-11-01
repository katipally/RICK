import Foundation
import RHome
import RTools
import Testing
@testable import RModels

private func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

@Suite struct EmbeddingGemmaOfflineTests {
    @Test func missingModelIsNotInstalledAndNeverLoads() async throws {
        let empty = FileManager.default.temporaryDirectory.appending(path: "rick-embed-\(UUID().uuidString)")
        let model = EmbeddingGemma(directory: empty)
        await #expect(throws: EmbedderError.notInstalled) { try await model.embed(["a"], as: .document) }
        #expect(!EmbeddingGemmaInstall.isInstalled(empty))
    }

    @Test func shortMemoryIsReportedNotThrownAsACrash() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rick-embed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in EmbeddingGemmaInstall.files.map(\.name) + [EmbeddingGemmaInstall.weightsName] { FileManager.default.createFile(atPath: folder.appending(path: name).path, contents: Data()) }
        let model = EmbeddingGemma(directory: folder, availableMemory: { 0 })
        await #expect(throws: EmbedderError.self) { try await model.embed(["a"], as: .document) }
    }
}

/// Downloads the model into the real models folder when it is missing (about 190 MB), then checks the vectors against mlx-vlm's reference.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_EMBED_TESTS"] == "1"))
struct EmbeddingGemmaRealTests {
    @Test func vectorsMatchTheReferenceAndRankByMeaning() async throws {
        try configureTestMetalLibrary()
        let model = EmbeddingGemma.standard()
        try await model.install()
        let query = try await model.embed(["tax forms"], as: .query)[0]
        let document = try await model.embed(["1099-INT_2024.pdf"], as: .document)[0]
        #expect(query.count == 256)
        let reference: [Float] = [0.0238, -0.0334, 0.0312, -0.0639, -0.0361, 0.0631]
        for (got, want) in zip(query, reference) { #expect(abs(got - want) < 0.01) }
        let plumber = try await model.embed(["invoice for the plumber"], as: .document)[0]
        let asked = try await model.embed(["money paid to the plumber"], as: .query)[0]
        #expect(abs(dot(plumber, asked) - 0.8777) < 0.02)
        #expect(dot(plumber, asked) > dot(document, asked))
        #expect(abs(dot(query, query) - 1) < 1e-3)
        await model.unload()
    }
}
