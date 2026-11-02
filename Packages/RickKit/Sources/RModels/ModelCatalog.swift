import Foundation

public enum ModelCapability: String, Sendable, CaseIterable {
    case toolCalling, guidedGeneration, reasoning, vision
}

public struct ModelSpec: Sendable, Equatable, Identifiable {
    /// The value stored in `settings.json`.
    public let id: String
    public let displayName: String
    /// Nil for Apple's system model, which ships with macOS.
    public let huggingFaceID: String?
    public let diskBytes: Int64
    /// Memory the loaded model needs on top of what the system already uses.
    public let memoryBytes: Int64
    public let capabilities: Set<ModelCapability>
    /// Default context limit in tokens. Nil when the system decides.
    public let contextCap: Int?
    /// Extra turn-ending tokens required by this model's chat template.
    public let extraEOSTokens: Set<String>
    /// Gemma's recommended sampling temperature.
    public let temperature: Double?
    /// Gemma's recommended top-k, applied beside the top-p the backend sets.
    public let topK: Int?
    /// Extra-context KV estimate from the attention shapes, with allocator margin.
    public let contextBytesPerToken: Int64

    public var isDownloadable: Bool { huggingFaceID != nil }
    /// Folder name under `~/.rick/models`.
    public var folderName: String? { huggingFaceID?.replacingOccurrences(of: "/", with: "--") }

    /// The baseline includes the default context. Larger contexts need additional
    /// KV-cache headroom; use a conservative growth budget for these model families.
    public func memoryBytes(contextTokens: Int?) -> Int64 {
        guard let baseline = contextCap, let context = ModelCatalog.contextTokens(for: self, override: contextTokens) else { return memoryBytes }
        return memoryBytes + Int64(max(0, context - baseline)) * contextBytesPerToken
    }
}

public enum ModelCatalog {
    public static let apple = ModelSpec(id: "apple", displayName: "Apple on-device model", huggingFaceID: nil, diskBytes: 0, memoryBytes: 0,
        capabilities: [.toolCalling, .guidedGeneration], contextCap: nil, extraEOSTokens: [], temperature: nil, topK: nil, contextBytesPerToken: 0)
    // E2B: the process footprint peaked at 4.07 GB over the baseline (weights 2.94 GB, then a 12K token prompt), measured on a 16 GB M4 on 2026-11-02; plus 15%.
    // E4B is not measured: the same ratios on its 5.2 GB download give about 6.8 GB.
    public static let gemmaE2B = ModelSpec(id: "gemma4-e2b", displayName: "Gemma 4 E2B", huggingFaceID: "mlx-community/gemma-4-e2b-it-4bit",
        diskBytes: 3_583_086_498, memoryBytes: 4_700_000_000,
        capabilities: [.toolCalling, .guidedGeneration, .reasoning, .vision], contextCap: 16_384, extraEOSTokens: ["<turn|>"], temperature: 1.0, topK: 64, contextBytesPerToken: 32_768)
    public static let gemmaE4B = ModelSpec(id: "gemma4-e4b", displayName: "Gemma 4 E4B", huggingFaceID: "mlx-community/gemma-4-e4b-it-4bit",
        diskBytes: 5_179_239_349, memoryBytes: 7_000_000_000,
        capabilities: [.toolCalling, .guidedGeneration, .reasoning, .vision], contextCap: 16_384, extraEOSTokens: ["<turn|>"], temperature: 1.0, topK: 64, contextBytesPerToken: 49_152)

    public static let all = [apple, gemmaE2B, gemmaE4B]
    /// What a fresh install selects, and what a removed or unknown id falls back to.
    public static let standard = gemmaE2B

    public static func spec(id: String) -> ModelSpec? { all.first { $0.id == id } }

    /// The model the settings ask for. An unknown id (hand edit, or a model Rick no longer ships) selects the default.
    public static func requested(model: String) -> ModelSpec { spec(id: model) ?? standard }

    /// Settings override the catalog default; the floor keeps a typo from starving the reply budget.
    public static func contextTokens(for spec: ModelSpec, override: Int?) -> Int? {
        guard let cap = spec.contextCap else { return nil }
        return min(max(override ?? cap, 2_048), 131_072)
    }
}
