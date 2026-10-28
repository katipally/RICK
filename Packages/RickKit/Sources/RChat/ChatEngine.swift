import Foundation

/// Bridges Apple's cumulative response snapshots into the chat lifecycle.
public struct ChatEngine: Sendable {
    private let model: any ChatModel
    public init(model: any ChatModel = AppleFoundationModel()) { self.model = model }
    public func run(_ request: ModelRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                continuation.yield(.runStarted)
                var text = ""
                var completed = false
                do {
                    for try await event in model.stream(request) {
                        try Task.checkCancellation()
                        switch event {
                        case .textSnapshot(let snapshot):
                            text = snapshot
                            continuation.yield(.textSnapshot(snapshot))
                        case .contextTrimmed: continuation.yield(.contextTrimmed)
                        case .stop(let reason):
                            completed = true
                            continuation.yield(.assistantMessage(.assistant(text)))
                            continuation.yield(.completed(reason))
                        }
                    }
                    try Task.checkCancellation()
                    if !completed { continuation.yield(.failed("The local model stopped before finishing its reply. Try again.")) }
                } catch is CancellationError {
                    continuation.yield(.aborted)
                } catch { continuation.yield(.failed(error.localizedDescription)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
