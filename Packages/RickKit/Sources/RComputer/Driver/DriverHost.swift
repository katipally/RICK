import Foundation
import os
import RChat

/// The computer driver Rick runs in its own process. RComputerNative links it and installs it; this package never depends on the library, so it builds and tests without it.
public protocol DriverBackend: Sendable {
    /// The tool's MCP `tools/call` result.
    func call(name: String, arguments: JSONValue) async throws -> JSONValue
    /// Abandons every call now running except `end_session`, which releases the foreground hold.
    func cancel() async
    /// Ends the driver for good. Later calls fail.
    func stop() async
}

/// One door to the driver. Its tools change focus and the pointer for the whole machine, so calls run one at a time, in order.
public actor DriverHost {
    public static let shared = DriverHost()

    private static let callTimeout = Duration.seconds(120)
    private let backend: OSAllocatedUnfairLock<(any DriverBackend)?>
    private var current: (any DriverBackend)? { backend.withLock { $0 } }
    private let lockedHandler: OSAllocatedUnfairLock<(@Sendable () async -> String?)?>
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Asked when a call fails because the screen is locked. A returned line replaces the driver's own text in what the model sees; nil keeps it.
    public nonisolated var onLocked: (@Sendable () async -> String?)? {
        get { lockedHandler.withLock { $0 } }
        set { lockedHandler.withLock { $0 = newValue } }
    }

    public init(backend: (any DriverBackend)? = nil, onLocked: (@Sendable () async -> String?)? = nil) {
        self.backend = OSAllocatedUnfairLock(initialState: backend)
        lockedHandler = OSAllocatedUnfairLock(initialState: onLocked)
    }

    /// A call is running or queued, so a visual-only move can skip its turn instead of waiting behind it.
    public var isBusy: Bool { busy }

    public static func install(backend: any DriverBackend) { shared.backend.withLock { $0 = backend } }

    public func call(name: String, arguments: JSONValue) async throws -> JSONValue {
        guard let backend = current else { throw ChatError.unavailable("The computer driver is not linked into this build.") }
        await acquire(); defer { release() }
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: JSONValue?.self) { group in
            group.addTask { try await backend.call(name: name, arguments: arguments) }
            group.addTask { try await Task.sleep(for: Self.callTimeout); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let result = first else { throw ChatError.unavailable("The computer driver took too long to answer.") }
            return result
        }
    }

    /// Abandons the call now running. The next call runs as usual.
    public func cancelInFlight() async { await current?.cancel() }

    /// Ends the driver for good, for a quit.
    public func stop() async { await current?.stop() }

    private func acquire() async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
