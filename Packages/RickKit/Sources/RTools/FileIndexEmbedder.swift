import Foundation

public enum EmbeddingRole: Sendable { case document, query }

public enum EmbedderError: Error, Sendable, Equatable {
    case notInstalled
    /// Memory is short or the model failed to load; the index retries later and keyword search carries on.
    case unavailable(String)
}

/// The model behind semantic search. The index never needs it: without one, or while it is missing, search is keywords only.
public protocol EntryEmbedder: Sendable {
    /// Names the model, revision, precision and width. Stored vectors made under another signature are dropped and made again.
    var signature: String { get }
    /// Width of every returned vector.
    var dimensions: Int { get }
    /// Unit length vectors, one per text, in order.
    func embed(_ texts: [String], as role: EmbeddingRole) async throws -> [[Float]]
    /// Fetches the model when it is not on disk. Throws when offline; safe to call again.
    func install() async throws
    /// Frees the model's memory; the next `embed` loads it again.
    func unload() async
}
