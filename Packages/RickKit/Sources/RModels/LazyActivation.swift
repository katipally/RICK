import Foundation

/// Runs one activation the first time a turn asks for it and hands every later caller the same result,
/// so a turn that never lands on the local model never loads it.
public actor LazyActivation {
    private let activate: @Sendable () async -> ModelRuntime.Activation
    private var running: Task<ModelRuntime.Activation, Never>?

    public init(_ activate: @escaping @Sendable () async -> ModelRuntime.Activation) { self.activate = activate }

    /// A caller that is cancelled cancels the activation, which ends a load that Stop no longer wants.
    public func get() async -> ModelRuntime.Activation {
        let task = running ?? Task { await activate() }
        running = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Whether the model was asked for, once any load in flight has ended. The reply that asked for it owes the runtime a `finish()`.
    public func wasUsed() async -> Bool {
        guard let running else { return false }
        _ = await running.value
        return true
    }
}
