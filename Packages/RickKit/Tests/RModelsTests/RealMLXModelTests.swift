import Foundation
import RChat
import RHome
import Testing
@testable import RModels

private final class Anchor {}

/// SwiftPM builds MLX's GPU library into a resource bundle that MLX only finds next to the running binary.
private func placeMetalLibraryBesideTests() throws {
    let test = Bundle(for: Anchor.self).bundleURL
    let library = test.deletingLastPathComponent().appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib")
    let target = test.appendingPathComponent("Contents/MacOS/mlx.metallib")
    if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: library, to: target) }
}

// Loads a model that is already under ~/.rick/models (or RICK_HOME). It never downloads.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_MLX_TESTS"] == "1"))
struct RealMLXModelTests {
    @Test func downloadedStandardModelAnswers() async throws {
        let folders = ModelFolders(root: RickHome.resolved().models)
        let spec = ModelCatalog.standard
        guard folders.isDownloaded(spec) else {
            Issue.record("\(spec.displayName) is not under \(folders.root.path). Download it from Rick's Settings first.")
            return
        }
        try placeMetalLibraryBesideTests()
        let runtime = ModelRuntime(folders: folders)
        let activation = await runtime.activate(requested: spec, contextTokens: nil, idleMinutes: 1)
        defer { Task { await runtime.finish(); await runtime.unload() } }
        #expect(activation.choice.spec == spec)
        var text = "", thinking = ""
        let request = ModelRequest(system: "Answer briefly.", messages: [.user("What is two plus two?")], maxTokens: 128)
        for try await event in FoundationChatModel(backend: activation.backend).stream(request) {
            if case .textSnapshot(let snapshot) = event { text = snapshot }
            if case .thinkingSnapshot(let snapshot) = event { thinking = snapshot }
        }
        #expect(text.contains("4"))
        print("reasoning surfaced: \(!thinking.isEmpty)")
    }
}
