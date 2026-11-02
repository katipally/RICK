import CoreGraphics
import Foundation
import os
import FoundationModels
import MLX
import MLXFoundationModels
import MLXLMCommon
@testable import RChat
import RHome
import Testing
@testable import RModels

@Generable private struct LookupArguments { @Guide(description: "What to look up. Be specific and include every detail the user gave.") var query: String }
private let lookups = OSAllocatedUnfairLock(initialState: 0)
private struct LookupTool: FoundationModels.Tool {
    let name: String
    let description: String
    func call(arguments: LookupArguments) async throws -> String {
        lookups.withLock { $0 += 1 }
        return "Source record: the item \(arguments.query) is owned by Dana and was updated on 2026-10-03."
    }
}

/// About 3,000 tokens of tool schemas, like Rick's own tool set.
private let syntheticTools: [any FoundationModels.Tool] = (1...12).map { index in
    LookupTool(name: "lookup_source_\(index)", description: String(repeating: "Search source number \(index) for records that match a free text query and return the closest entries with their titles, dates and owners. Use it only when the answer cannot be given from the conversation. ", count: 4))
}

private struct TurnResult {
    var text: String, thinking: String
    var promptTokens: Int, cachedTokens: Int
    var firstSeconds: Double, totalSeconds: Double
}

private func seconds(since instant: ContinuousClock.Instant) -> Double {
    let elapsed = ContinuousClock.now - instant
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}

/// Greedy decoding, so two runs of the same prompt can be compared exactly.
private func greedy(_ backend: LocalBackend) -> GenerationOptions {
    var options = backend.options(maximumResponseTokens: 160)
    options.samplingMode = .greedy
    options.temperature = 0
    return options
}

private func runTurn(_ backend: LocalBackend, _ request: ModelRequest, onFirstOutput: (@Sendable () -> Void)? = nil) async throws -> TurnResult {
    let prepared = try LocalTranscript.prepare(request)
    let session = LanguageModelSession(model: backend.model, tools: syntheticTools, transcript: Transcript(entries: prepared.instructions + prepared.history))
    var result = TurnResult(text: "", thinking: "", promptTokens: 0, cachedTokens: 0, firstSeconds: 0, totalSeconds: 0)
    let began = ContinuousClock.now
    for try await snapshot in session.streamResponse(to: prepared.prompt, options: greedy(backend)) {
        let thinking = LocalTranscript.reasoning(in: snapshot.transcriptEntries)
        if result.firstSeconds == 0, !snapshot.content.isEmpty || !thinking.isEmpty { result.firstSeconds = seconds(since: began); onFirstOutput?() }
        result.text = snapshot.content; result.thinking = thinking
        result.promptTokens = snapshot.usage.input.totalTokenCount; result.cachedTokens = snapshot.usage.input.cachedTokenCount
    }
    result.totalSeconds = seconds(since: began)
    return result
}

private let system = "You are Rick, a helpful AI assistant. Answer in one short sentence. Use tools only when the request needs them."
private let questions = ["Name one primary color.", "Name a fruit that has that color.", "Spell that fruit's name backwards."]

private func request(_ history: [NeutralMessage], turn: Int) -> ModelRequest {
    ModelRequest(system: system, messages: history, maxTokens: 160, turnContext: "Now: 2026-11-01 10:0\(turn) Europe/Berlin.")
}

/// The production rule with this device's size as the free memory, since live free memory on a busy Mac often reads below the cache headroom.
private func installDeviceAdmission() {
    MLXLanguageModel.setPromptCacheAdmission { _, bytes in PromptCacheBudget.admits(bytes: bytes, reserved: .max, available: deviceMemory) }
}

private func activate() async throws -> (ModelRuntime, LocalBackend, ModelSpec) {
    try configureTestMetalLibrary()
    let folders = ModelFolders(root: RickHome.resolved().models)
    let spec = try deviceModel(in: folders)
    let runtime = ModelRuntime(folders: folders, availableMemory: { deviceMemory }, load: MLXBackend.load)
    let activation = await runtime.activate(requested: spec, contextTokens: nil, idleMinutes: 1)
    try #require(activation.choice.spec == spec, "Selected model was not exercised: \(activation.choice.banner ?? "unknown fallback")")
    installDeviceAdmission()
    return (runtime, activation.backend, spec)
}

/// Needs a model already under `RICK_HOME/models`; it never downloads or writes there.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_MLX_TESTS"] == "1"))
struct PromptCacheReuseTests {

    private func conversation(_ backend: LocalBackend, _ questions: [String] = questions) async throws -> [TurnResult] {
        var history: [NeutralMessage] = []
        var results: [TurnResult] = []
        for (turn, question) in questions.enumerated() {
            history.append(.user(question))
            let result = try await runTurn(backend, request(history, turn: turn))
            results.append(result)
            history.append(.assistant(result.text))
        }
        return results
    }

    @Test func cachedRepliesEqualUncachedRepliesAndSkipThePrefix() async throws {
        let (runtime, backend, spec) = try await activate()
        MLXLanguageModel.setPromptCacheAdmission(nil)
        _ = try await runTurn(backend, request([.user("Hi")], turn: 9))
        installDeviceAdmission()
        let cached = try await conversation(backend)
        let footprint = MLXLanguageModel.promptCacheFootprint
        MLXLanguageModel.setPromptCacheAdmission(nil)
        let plain = try await conversation(backend)
        installDeviceAdmission()
        await runtime.finish()
        await runtime.unload()

        for (turn, pair) in zip(cached, plain).enumerated() {
            #expect(pair.0.text == pair.1.text, "turn \(turn + 1) text differs")
            #expect(pair.0.thinking == pair.1.thinking, "turn \(turn + 1) reasoning differs")
            #expect(pair.0.promptTokens == pair.1.promptTokens, "turn \(turn + 1) prompt token count differs")
            #expect(pair.1.cachedTokens == 0)
        }
        #expect(cached[0].cachedTokens == 0)
        #expect(cached[1].cachedTokens > 1_000 && cached[2].cachedTokens > cached[1].cachedTokens)
        let metrics = zip(cached, plain).enumerated().map { turn, pair in
            ["turn": Double(turn + 1), "prompt_tokens": Double(pair.0.promptTokens), "reused_tokens": Double(pair.0.cachedTokens),
             "cached_first_s": pair.0.firstSeconds, "plain_first_s": pair.1.firstSeconds] as [String: Double]
        }
        let json = try JSONSerialization.data(withJSONObject: ["model": spec.id, "turns": metrics, "cache_tokens": footprint?.tokens ?? 0, "cache_bytes": footprint?.bytes ?? 0] as [String: Any])
        print("PROMPT_CACHE_BENCHMARK \(String(decoding: json, as: UTF8.self))")
    }

    @Test func toolRoundsAndTheFollowUpReuseTheCache() async throws {
        let (runtime, backend, _) = try await activate()
        let asks = ["Use lookup_source_3 to look up the item zebra and tell me who owns it.", "When was it last updated?"]
        MLXLanguageModel.dropPromptCache()
        lookups.withLock { $0 = 0 }
        let cached = try await conversation(backend, asks)
        let cachedLookups = lookups.withLock { $0 }
        MLXLanguageModel.setPromptCacheAdmission(nil)
        lookups.withLock { $0 = 0 }
        let plain = try await conversation(backend, asks)
        installDeviceAdmission()
        await runtime.finish()
        await runtime.unload()

        #expect(cachedLookups > 0, "The model never called the tool, so no continuation round was exercised")
        #expect(cachedLookups == lookups.withLock { $0 })
        // The follow-up is only reported: other prefill chunk boundaries change float rounding, which can flip a greedy near-tie.
        #expect(cached[0].text == plain[0].text && cached[0].thinking == plain[0].thinking, "The tool turn differs: cached [\(cached[0].text)] plain [\(plain[0].text)]")
        #expect(cached[1].cachedTokens > 1_000)
        print("PROMPT_CACHE_TOOLS follow_up_identical=\(cached[1].text == plain[1].text) lookups=\(cachedLookups) reused=\(cached.map(\.cachedTokens)) prompt=\(cached.map(\.promptTokens)) cached_first_s=\(cached.map(\.firstSeconds)) plain_first_s=\(plain.map(\.firstSeconds))")
    }

    /// The cache keeps a prompt's KV by trimming full-attention layers and restoring a copy of sliding-window layers.
    /// Same chunking on both sides, so an exact rewind must reproduce a cache that never decoded, bit for bit.
    @Test func rewindingGeneratedTokensIsExactForSlidingWindowLayers() async throws {
        let (runtime, backend, _) = try await activate()
        let model = try #require(backend.model as? MLXLanguageModel)
        let container = try await model.loadContainer()
        let (rewound, trimOnly, chunking) = try await container.perform { context -> (Float, Float, Float) in
            let text = (1...400).map { "Entry \($0) records the owner, the date and the status of item \($0 * 7)." }.joined(separator: " ")
            let tokens = Array(context.tokenizer.encode(text: text, addSpecialTokens: false).prefix(2_400))
            let boundary = 2_100
            func lastLogits(_ cache: [KVCache], _ part: ArraySlice<Int>, step: Int? = nil) throws -> MLXArray {
                guard case .logits(let output) = try context.model.prepare(
                    LMInput(tokens: MLXArray(Array(part))), cache: cache, state: nil, prefill: PrefillParameters(stepSize: step))
                else { fatalError("The model left tokens unprocessed") }
                let last = output.logits[0, -1].asType(.float32)
                eval(last, cache.flatMap { $0.innerState() })
                return last
            }
            func decode(_ cache: [KVCache]) {
                for token in tokens[boundary ..< boundary + 40] {
                    let step = context.model(LMInput.Text(tokens: MLXArray([token]).reshaped(1, 1)), cache: cache, state: nil)
                    eval(step.logits, cache.flatMap { $0.innerState() })
                }
            }
            // A probe of one token right after the boundary sees every window row the rewind got wrong.
            let probe = tokens[boundary ... boundary]
            let reference = try context.model.newCache(parameters: nil)
            _ = try lastLogits(reference, tokens[..<boundary])
            let expected = try lastLogits(reference, probe)

            let cache = try context.model.newCache(parameters: nil)
            _ = try lastLogits(cache, tokens[..<boundary])
            let saved = cache.map { type(of: $0) == KVCacheSimple.self ? nil : $0.copy() }
            decode(cache)
            var restored = cache
            for index in restored.indices {
                if let copy = saved[index] { restored[index] = copy } else { restored[index].trim(40) }
            }
            #expect(restored.allSatisfy { $0.offset == boundary })

            // Control: trimming a wrapped sliding-window layer is not an exact rewind.
            let naive = try context.model.newCache(parameters: nil)
            _ = try lastLogits(naive, tokens[..<boundary])
            decode(naive)
            naive.forEach { $0.trim(40) }

            let whole = tokens[...boundary]
            let chunked = (try lastLogits(try context.model.newCache(parameters: nil), whole) - lastLogits(try context.model.newCache(parameters: nil), whole, step: 200)).abs().max().item(Float.self)
            return ((try lastLogits(restored, probe) - expected).abs().max().item(Float.self),
                    (try lastLogits(naive, probe) - expected).abs().max().item(Float.self), chunked)
        }
        await runtime.finish()
        await runtime.unload()
        print("PROMPT_CACHE_REWIND exact_rewind_max_abs=\(rewound) trim_only_max_abs=\(trimOnly) other_chunking_max_abs=\(chunking)")
        #expect(rewound == 0, "Restoring the sliding-window layers must reproduce the cache exactly")
        #expect(trimOnly > 0, "The control should show that trimming alone is not exact")
    }

    @Test func cancelAndUnloadFreeTheCache() async throws {
        let (runtime, backend, _) = try await activate()
        MLXLanguageModel.dropPromptCache()
        var history: [NeutralMessage] = [.user(questions[0])]
        let first = try await runTurn(backend, request(history, turn: 0))
        #expect(MLXLanguageModel.promptCacheFootprint != nil)

        history += [.assistant(first.text), .user("Count from 1 to 150 with a space between the numbers and write nothing else.")]
        let prepared = try LocalTranscript.prepare(request(history, turn: 1))
        let session = LanguageModelSession(model: backend.model, tools: syntheticTools, transcript: Transcript(entries: prepared.instructions + prepared.history))
        let stopped = Task { try await session.respond(to: prepared.prompt, options: greedy(backend)) }
        try await Task.sleep(for: .seconds(1))
        stopped.cancel()
        _ = try? await stopped.value
        try await Task.sleep(for: .seconds(3))
        #expect(MLXLanguageModel.promptCacheFootprint == nil, "A cancelled reply must not leave a cache behind")

        _ = try await runTurn(backend, request(history, turn: 1))
        #expect(MLXLanguageModel.promptCacheFootprint != nil)
        await runtime.finish()
        await runtime.unload()
        #expect(MLXLanguageModel.promptCacheFootprint == nil, "Unloading the model must free the cache")
    }

    /// The count the context budget uses must land on the prompt the model prefills: tools, markup and an image included.
    @Test func theTokenCountMatchesWhatTheModelPrefills() async throws {
        let (runtime, backend, _) = try await activate()
        let model = try #require(backend.model as? MLXLanguageModel)
        let tools: [any FoundationModels.Tool] = Array(syntheticTools.prefix(3))
        let context = try #require(CGContext(data: nil, width: 1000, height: 700, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 700))
        let image = try #require(context.makeImage())
        let instructions = Transcript.Entry.instructions(.init(segments: [.text(.init(content: "You are Rick. Answer briefly."))], toolDefinitions: []))
        let text = Transcript.Entry.prompt(.init(segments: [.text(.init(content: "What is the code for the lookup?"))]))
        let withImage = Transcript.Entry.prompt(.init(segments: [.attachment(.init(content: .image(.init(image)))), .text(.init(content: "What colour is this?"))]))
        for entries in [[instructions, text], [instructions, withImage]] {
            let exact = try await model.promptTokenCount(for: entries, tools: tools.map { Transcript.ToolDefinition(tool: $0) })
            let counted = try await backend.tokenCount(entries, tools)
            print("TOKEN_COUNT exact=\(exact) counted=\(counted)")
            #expect(counted >= exact - 1 && counted - exact <= 12, "counted \(counted), prefilled \(exact)")
        }
        await runtime.finish()
        await runtime.unload()
    }
}
