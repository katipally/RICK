import Foundation

/// A local backend that is loaded the first time something needs it, so a turn that a cloud model answers never loads one.
/// `contextSize` is what the loaded backend will report, known before it loads so prompts can be sized.
public struct DeferredBackend: Sendable {
    public let contextSize: Int
    private let load: @Sendable () async -> LocalBackend

    /// `load` runs on every call, so it must hand back the same backend after the first.
    public init(contextSize: Int, load: @escaping @Sendable () async -> LocalBackend) { self.contextSize = contextSize; self.load = load }
    public init(_ backend: LocalBackend) { self.init(contextSize: backend.contextSize) { backend } }

    public func callAsFunction() async -> LocalBackend { await load() }
}
