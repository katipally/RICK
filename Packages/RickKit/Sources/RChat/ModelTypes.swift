import Foundation

public struct ModelRequest: Sendable {
    public var system: String
    public var messages: [NeutralMessage]
    public var maxTokens: Int
    public init(system: String = "", messages: [NeutralMessage], maxTokens: Int = 512) {
        self.system = system; self.messages = messages; self.maxTokens = maxTokens
    }
}

public struct Usage: Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public init(inputTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
    }
}
public enum StopReason: Sendable, Equatable { case endTurn, maxTokens }
public enum ModelStreamEvent: Sendable, Equatable {
    case textSnapshot(String)
    case thinkingSnapshot(String)
    case toolStep(ToolStepEvent)
    case contextTrimmed
    case stop(StopReason)
}
public protocol ChatModel: Sendable {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error>
    /// Returns once the work behind `stream` has unwound, which can lag a consumer that cancelled.
    func finished() async
}
public extension ChatModel {
    func finished() async {}
}
public enum ChatError: Error, LocalizedError, Equatable {
    case unavailable(String)
    case invalidRequest(String)
    case contextTooLarge
    case contextExhaustedMidTask
    case systemFailure(stage: String, detail: String)
    case imagesUnavailable
    case invalidImage
    case declined(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason), .invalidRequest(let reason), .declined(let reason): return reason
        case .contextTooLarge: return "This message, its attachments, or your custom instructions exceed the local model’s context window. Shorten them and try again."
        case .contextExhaustedMidTask: return "This task used up the model’s context after some steps had already run, so Rick stopped instead of repeating them. Try a shorter task, start a new chat, or switch to a model with a larger context."
        case .systemFailure(let stage, let detail): return "The local model couldn’t \(stage). \(detail) Try again or start a new conversation."
        case .imagesUnavailable: return "The selected model does not support image input. You can still chat and attach text files."
        case .invalidImage: return "Rick couldn’t decode an attached image. Remove it and attach it again."
        }
    }
}
