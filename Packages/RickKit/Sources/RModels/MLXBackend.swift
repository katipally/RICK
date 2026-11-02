import Foundation
import FoundationModels
import MLXFoundationModels
import MLXLLM
import MLXLMCommon
import MLXVLM
import RChat
import Tokenizers

/// Hands MLX the folder Rick already downloaded, so loading never reaches the network.
struct LocalSnapshot: Downloader {
    let directory: URL
    let name: String
    func download(id: String, revision: String?, matching patterns: [String], useLatest: Bool, progressHandler: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path) else { throw ModelError.notDownloaded(name) }
        return directory
    }
}

struct TransformersTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
        do { return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext) }
        catch Tokenizers.TokenizerError.missingChatTemplate { throw MLXLMCommon.TokenizerError.missingChatTemplate }
    }
}

extension ModelCapability {
    var foundation: LanguageModelCapabilities.Capability {
        switch self {
        case .toolCalling: .toolCalling
        case .guidedGeneration: .guidedGeneration
        case .reasoning: .reasoning
        case .vision: .vision
        }
    }
}

enum MLXBackend {
    /// Gemma 4's default image budget (280 soft tokens) plus the begin and end markers, for when the processor settings are unknown.
    static let imageTokens = 282

    /// Tokens one image takes, as `Gemma4Processor.prepare` expands its placeholder: the soft tokens of the aspect-preserving
    /// resize it applies (a fixed budget of `maxSoftTokens`, 280 in the shipped config, at any size) between the begin and end markers.
    static func imageTokenBudget(width: Int, height: Int, processor: Gemma4ProcessorConfiguration) -> Int {
        let size = processor.aspectPreservingTargetSize(for: CGSize(width: width, height: height))
        return processor.softTokenCount(height: Int(size.height), width: Int(size.width)) + (processor.eoiTokenId == nil ? 1 : 2)
    }
    /// Chat-template markup around each message.
    static let messageOverhead = 8

    struct Loaded: Sendable {
        let model: MLXLanguageModel
        let tokenCount: @Sendable ([Transcript.Entry], [any FoundationModels.Tool]) async throws -> Int
        func backend(contextSize: Int, spec: ModelSpec) -> LocalBackend {
            PromptCacheBudget.configure(contextTokens: contextSize, spec: spec)
            MLXLanguageModel.setDefaultTopK(spec.topK)
            return LocalBackend(model: model, contextSize: contextSize,
                generationOptions: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.95),
                    temperature: spec.temperature),
                tokenCount: tokenCount)
        }
    }

    /// Loads `spec` from `directory`. Throws when the files are missing or MLX cannot load them.
    static func load(_ spec: ModelSpec, directory: URL) async throws -> Loaded {
        guard let repo = spec.huggingFaceID else { throw ModelError.notDownloaded(spec.displayName) }
        // MLX finds its model factories by class name at runtime, so both must be linked in.
        _ = (VLMModelFactory.shared, LLMModelFactory.shared)
        PromptCacheBudget.install()
        let snapshot = LocalSnapshot(directory: directory, name: spec.displayName)
        let model = MLXLanguageModel(
            configuration: ModelConfiguration(id: repo, extraEOSTokens: spec.extraEOSTokens),
            capabilities: spec.capabilities.map(\.foundation),
            weightsLocation: { _ in directory },
            load: { configuration, progress in
                try await loadModelContainer(from: snapshot, using: TransformersTokenizerLoader(), configuration: configuration, progressHandler: progress)
            })
        let tokenizer = try await model.loadContainer().tokenizer
        let cache = TokenCountCache { tokenizer.encode(text: $0, addSpecialTokens: false).count }
        let vision = try? JSONDecoder().decode(Gemma4ProcessorConfiguration.self, from: Data(contentsOf: directory.appendingPathComponent("processor_config.json")))
        let prefix = PrefixTokens()
        return Loaded(model: model) { entries, tools in
            // The instructions and tool declarations are most of a short chat and the part an estimate gets wrong, so the model's own template counts them.
            let lead = entries.prefix { if case .instructions = $0 { true } else { false } }
            guard let exact = try? await prefix.count(Array(lead), tools, model: model) else {
                return tokenCount(entries, tools, tokenizer: tokenizer, cache: cache, vision: vision)
            }
            return exact + tokenCount(Array(entries.dropFirst(lead.count)), [], tokenizer: tokenizer, cache: cache, vision: vision)
        }
    }

    static func tokenCount(_ entries: [Transcript.Entry], _ tools: [any FoundationModels.Tool], tokenizer: any MLXLMCommon.Tokenizer, cache: TokenCountCache? = nil, vision: Gemma4ProcessorConfiguration? = nil) -> Int {
        func count(_ text: String) -> Int { cache?.count(text) ?? tokenizer.encode(text: text, addSpecialTokens: false).count }
        func count(_ segments: [Transcript.Segment]) -> Int {
            segments.reduce(0) { total, segment in
                switch segment {
                case .text(let text): total + count(text.content)
                case .structure(let structure): total + count(structure.content.jsonString)
                case .attachment(let attachment):
                    if case .image(let image) = attachment.content, let vision {
                        total + imageTokenBudget(width: image.cgImage.width, height: image.cgImage.height, processor: vision)
                    } else { total + imageTokens }
                @unknown default: total
                }
            }
        }
        let history = entries.reduce(0) { total, entry in
            switch entry {
            case .instructions(let item): total + messageOverhead + count(item.segments)
            case .prompt(let item): total + messageOverhead + count(item.segments)
            case .response(let item): total + messageOverhead + count(item.segments)
            case .reasoning(let item): total + messageOverhead + count(item.segments)
            case .toolOutput(let item): total + messageOverhead + count(item.segments)
            case .toolCalls(let calls): total + messageOverhead + calls.reduce(0) { $0 + count($1.toolName + $1.arguments.jsonString) }
            @unknown default: total
            }
        }
        let schemas = tools.reduce(0) { total, tool in
            let schema = (try? JSONEncoder().encode(tool.parameters)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return total + count(tool.name + tool.description + schema)
        }
        return history + schemas
    }
}

/// The exact prefill length of the instructions and tool declarations every request repeats, recounted only when they change.
private actor PrefixTokens {
    private var last: (key: Int, count: Int)?

    func count(_ instructions: [Transcript.Entry], _ tools: [any FoundationModels.Tool], model: MLXLanguageModel) async throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hasher = Hasher()
        for case .instructions(let item) in instructions { for case .text(let text) in item.segments { hasher.combine(text.content) } }
        for tool in tools {
            hasher.combine(tool.name); hasher.combine(tool.description)
            hasher.combine((try? encoder.encode(tool.parameters)) ?? Data())
        }
        let key = hasher.finalize()
        if let last, last.key == key { return last.count }
        let count = try await model.promptTokenCount(for: instructions, tools: tools.map { Transcript.ToolDefinition(tool: $0) })
        last = (key, count)
        return count
    }
}
