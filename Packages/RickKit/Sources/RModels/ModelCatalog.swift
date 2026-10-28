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
    /// Large model that is opt-in and only loads when memory allows.
    public let isDeep: Bool

    public var isDownloadable: Bool { huggingFaceID != nil }
    /// Folder name under `~/.rick/models`.
    public var folderName: String? { huggingFaceID?.replacingOccurrences(of: "/", with: "--") }
}

public enum ModelCatalog {
    public static let apple = ModelSpec(id: "apple", displayName: "Apple on-device model", huggingFaceID: nil, diskBytes: 0, memoryBytes: 0,
        capabilities: [.toolCalling, .guidedGeneration], contextCap: nil, isDeep: false)
    public static let qwen4B = ModelSpec(id: "qwen3.5-4b", displayName: "Qwen3.5 4B", huggingFaceID: "mlx-community/Qwen3.5-4B-4bit",
        diskBytes: 3_061_000_000, memoryBytes: 4_500_000_000,
        capabilities: [.toolCalling, .guidedGeneration, .reasoning, .vision], contextCap: 16_384, isDeep: false)
    public static let qwen9B = ModelSpec(id: "qwen3.5-9b", displayName: "Qwen3.5 9B (Deep)", huggingFaceID: "mlx-community/Qwen3.5-9B-4bit",
        diskBytes: 5_977_000_000, memoryBytes: 7_500_000_000,
        capabilities: [.toolCalling, .guidedGeneration, .reasoning, .vision], contextCap: 16_384, isDeep: true)

    public static let all = [apple, qwen4B, qwen9B]
    /// What a fresh install selects, and the fallback when Deep cannot load.
    public static let standard = qwen4B
    public static let deep = qwen9B

    public static func spec(id: String) -> ModelSpec? { all.first { $0.id == id } }

    /// The model the settings ask for. An unknown id means the file was edited by hand.
    public static func requested(model: String, deepMode: Bool) -> ModelSpec {
        deepMode ? deep : (spec(id: model).flatMap { $0.isDeep ? nil : $0 } ?? standard)
    }

    /// Settings override the catalog default; the floor keeps a typo from starving the reply budget.
    public static func contextTokens(for spec: ModelSpec, override: Int?) -> Int? {
        guard let cap = spec.contextCap else { return nil }
        return min(max(override ?? cap, 2_048), 131_072)
    }
}
