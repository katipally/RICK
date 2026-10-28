import Foundation

/// Explicitly selected workflows run on demand; registering them never changes
/// the ordinary chat model or touches the desktop.
public struct SkillExecutionModel: ChatModel {
    private let execute: @Sendable (ModelRequest) async throws -> String
    public init(execute: @escaping @Sendable (ModelRequest) async throws -> String) { self.execute = execute }
    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let answer = try await execute(request)
                    try Task.checkCancellation()
                    continuation.yield(.textSnapshot(answer)); continuation.yield(.stop(.endTurn)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
