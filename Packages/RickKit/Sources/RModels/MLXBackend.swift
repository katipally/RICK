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
    /// Minimum reserve per image. Larger previews need more visual context.
    static let imageTokens = 1_024
    static func imageTokenBudget(width: Int, height: Int) -> Int {
        // Qwen's merged patches cover 28 x 28 pixels; include template overhead.
        // This is a conservative fitting estimate, not a measured tokenizer count.
        max(imageTokens, ((width + 27) / 28) * ((height + 27) / 28) + 256)
    }
    /// Chat-template markup around each message.
    static let messageOverhead = 8

    struct Loaded: Sendable {
        let model: MLXLanguageModel
        let tokenCount: @Sendable ([Transcript.Entry], [any FoundationModels.Tool]) -> Int
        func backend(contextSize: Int, spec: ModelSpec) -> LocalBackend {
            PromptCacheBudget.configure(contextTokens: contextSize, spec: spec)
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
        return Loaded(model: model) { entries, tools in tokenCount(entries, tools, tokenizer: tokenizer, cache: cache) }
    }

    static func tokenCount(_ entries: [Transcript.Entry], _ tools: [any FoundationModels.Tool], tokenizer: any MLXLMCommon.Tokenizer, cache: TokenCountCache? = nil) -> Int {
        func count(_ text: String) -> Int { cache?.count(text) ?? tokenizer.encode(text: text, addSpecialTokens: false).count }
        func count(_ segments: [Transcript.Segment]) -> Int {
            segments.reduce(0) { total, segment in
                switch segment {
                case .text(let text): total + count(text.content)
                case .structure(let structure): total + count(structure.content.jsonString)
                case .attachment(let attachment):
                    if case .image(let image) = attachment.content {
                        total + imageTokenBudget(width: image.cgImage.width, height: image.cgImage.height)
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
            default: total
            }
        }
        let schemas = tools.reduce(0) { total, tool in
            let schema = (try? JSONEncoder().encode(tool.parameters)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return total + count(tool.name + tool.description + schema)
        }
        return history + schemas
    }
}
