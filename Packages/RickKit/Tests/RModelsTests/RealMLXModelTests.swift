import Foundation
import FoundationModels
import MLX
import RChat
import RHome
import Testing
@testable import RModels

final class Anchor {}

@Generable private struct ModelMathAnswer { var number: Int }
@Generable private struct ModelProbeArguments { var request: String }
private actor ModelProbe {
    let code = UUID().uuidString
    var calls = 0
    func lookup() -> String { calls += 1; return code }
}
private struct ModelProbeTool: Tool {
    let name = "lookup_test_code"
    let description = "Returns the current test code. Always call this to look up the code; it cannot be guessed."
    let probe: ModelProbe
    func call(arguments: ModelProbeArguments) async throws -> String { await probe.lookup() }
}

/// SwiftPM's test runner does not expose the resource bundle to MLX's automatic lookup.
/// Use the supported override rather than modifying an already-signed test bundle.
func configureTestMetalLibrary() throws {
    let test = Bundle(for: Anchor.self).bundleURL
    let library = test.deletingLastPathComponent().appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib")
    try #require(FileManager.default.fileExists(atPath: library.path))
    GPU.metallib = library
}

/// Reclaimable memory on a busy Mac reads low, so the real device size stands in for the free-memory gate.
let deviceMemory = Int64(ProcessInfo.processInfo.physicalMemory)

/// `RICK_TEST_MODEL` if set, otherwise the first downloaded catalog model that fits this device. Skips when none does.
func deviceModel(in folders: ModelFolders) throws -> ModelSpec {
    let environmentID = ProcessInfo.processInfo.environment["RICK_TEST_MODEL"]
    let candidates = try environmentID.map { id in [try #require(ModelCatalog.spec(id: id), "Unknown RICK_TEST_MODEL: \(id)")] }
        ?? [ModelCatalog.standard] + ModelCatalog.all
    guard let spec = candidates.first(where: { $0.isDownloadable && folders.isDownloaded($0) && ModelSelection.fitsInMemory($0, available: deviceMemory) }) else {
        let names = candidates.filter(\.isDownloadable).map(\.displayName).joined(separator: ", ")
        try Test.cancel("Skipped: none of [\(names)] is both downloaded under \(folders.root.path) and fits this device's \(ByteCountFormatter.string(fromByteCount: deviceMemory, countStyle: .memory)) of memory.")
    }
    return spec
}

// Loads a model that is already under ~/.rick/models (or RICK_HOME). It never downloads.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_MLX_TESTS"] == "1"))
struct RealMLXModelTests {
    @Test func downloadedSelectedModelAnswersCallsToolsAndGeneratesStructures() async throws {
        let folders = ModelFolders(root: RickHome.resolved().models)
        let spec = try deviceModel(in: folders)
        try configureTestMetalLibrary()
        let runtime = ModelRuntime(folders: folders, availableMemory: { deviceMemory }, load: MLXBackend.load)
        let began = ContinuousClock.now
        let activation = await runtime.activate(requested: spec, contextTokens: nil, idleMinutes: 1)
        do {
            try #require(activation.choice.spec == spec, "Selected model was not exercised: \(activation.choice.banner ?? "unknown fallback")")
            try await exercise(activation.backend, spec: spec, loadSeconds: seconds(since: began))
        } catch {
            await runtime.finish()
            await runtime.unload()
            throw error
        }
        await runtime.finish()
        await runtime.unload()
    }

    private func exercise(_ backend: LocalBackend, spec: ModelSpec, loadSeconds: Double) async throws {
        var text = "", thinking = ""
        var firstVisibleSeconds: Double?
        let began = ContinuousClock.now
        let request = ModelRequest(system: "Answer briefly.", messages: [.user("What is two plus two?")], maxTokens: 128)
        let chat = FoundationChatModel(backend: backend)
        for try await event in chat.stream(request) {
            if case .textSnapshot(let snapshot) = event { text = snapshot }
            if case .thinkingSnapshot(let snapshot) = event { thinking = snapshot }
            if firstVisibleSeconds == nil, !text.isEmpty || !thinking.isEmpty { firstVisibleSeconds = seconds(since: began) }
        }
        await chat.finished()
        #expect(text.contains("4") || text.lowercased().contains("four"))
        let generationSeconds = seconds(since: began)

        let probe = ModelProbe()
        let toolChat = FoundationChatModel(backend: backend, tools: [ModelProbeTool(probe: probe)])
        var toolAnswer = ""
        for try await event in toolChat.stream(ModelRequest(system: "Use lookup_test_code and report its returned code exactly.",
            messages: [.user("Look up the current test code.")], maxTokens: 512)) {
            if case .textSnapshot(let snapshot) = event { toolAnswer = snapshot }
        }
        await toolChat.finished()
        #expect(await probe.calls > 0)
        #expect(toolAnswer.contains(probe.code))

        var options = backend.generationOptions
        options.maximumResponseTokens = 2_048
        let structured = try await LanguageModelSession(model: backend.model).respond(
            to: "Return the integer result of 2 + 2 in number.", generating: ModelMathAnswer.self, options: options)
        #expect(structured.content.number == 4)
        let metrics: [String: Double] = ["load_seconds": loadSeconds, "generation_seconds": generationSeconds,
            "first_visible_seconds": firstVisibleSeconds ?? generationSeconds,
            "gpu_active_bytes": Double(Memory.activeMemory), "gpu_peak_bytes": Double(Memory.peakMemory)]
        let json = try JSONEncoder().encode(metrics)
        print("MODEL_BENCHMARK model=\(spec.id) \(String(decoding: json, as: UTF8.self))")
    }

    private func seconds(since instant: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - instant
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}
