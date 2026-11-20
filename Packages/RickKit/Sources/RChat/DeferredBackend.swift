import Foundation
import os

/// A local backend that is loaded the first time something needs it, so a turn that a cloud model answers never loads one.
/// `contextSize` is what the loaded backend will report, known before it loads so prompts can be sized.
/// One that follows a route can differ from call to call; its `contextSize` is then the window of the model the route selects when the caller knows it, else the on-device one.
public struct DeferredBackend: Sendable {
    public let contextSize: Int
    private let load: @Sendable () async -> LocalBackend
    private let called = OSAllocatedUnfairLock(initialState: false)

    /// `load` runs on every call, so it must hand back the same backend after the first unless it follows a route.
    public init(contextSize: Int, load: @escaping @Sendable () async -> LocalBackend) { self.contextSize = contextSize; self.load = load }
    public init(_ backend: LocalBackend) { self.init(contextSize: backend.contextSize) { backend } }

    /// Whether anything has asked for the backend yet, which is how a turn learns the on-device model took part.
    public var wasUsed: Bool { called.withLock { $0 } }

    public func callAsFunction() async -> LocalBackend {
        called.withLock { $0 = true }
        return await load()
    }
}
