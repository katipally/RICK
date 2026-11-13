import Foundation
import FoundationModels
import RHome

/// A tool whose argument schema is built from data rather than from its `Arguments` type, so two tools with the same name and description can still differ.
/// A wrapper that forwards `parameters` forwards this too.
public protocol SchemaVariant {
    /// Equal for two instances exactly when their schemas are equal; need not be stable across launches.
    var schemaVariant: Int { get }
}

/// What a tool's argument schema costs the prompt. Tools are rebuilt every turn, so a tool is recognised by what the model sees of it (name and description) and its `SchemaVariant`;
/// the schema is encoded once per distinct tool instead of once per turn and again per model round. `GenerationSchema` is not Hashable, so it cannot be the key.
public enum ToolSchema {
    private struct Key: Hashable, Sendable { let name: String, description: String, variant: Int }
    private static let encoded = Memo<Key, String>(limit: 256)

    /// The schema as JSON, or empty when it cannot be encoded. Costs one encode per distinct tool, then O(name + description).
    public static func json(of tool: any Tool) -> String {
        encoded.value(for: Key(name: tool.name, description: tool.description, variant: (tool as? SchemaVariant)?.schemaVariant ?? 0)) {
            (try? JSONEncoder().encode(tool.parameters)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
    }

    public static func bytes(of tool: any Tool) -> Int { json(of: tool).utf8.count }
}
