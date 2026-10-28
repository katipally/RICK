import Foundation
import FoundationModels
import ImageIO
import os

public enum LocalModelStatus: Sendable, Equatable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unavailable
    public var isAvailable: Bool { self == .available }
    public var title: String {
        switch self {
        case .available: "Ready on this Mac"
        case .deviceNotEligible: "Apple Intelligence isn’t supported on this Mac"
        case .appleIntelligenceNotEnabled: "Turn on Apple Intelligence"
        case .modelNotReady: "Apple’s local model isn’t ready"
        case .unavailable: "Apple’s local model is unavailable"
        }
    }
    public var detail: String {
        switch self {
        case .available: "Rick uses Apple’s on-device model. No API key or cloud provider is needed."
        case .deviceNotEligible: "Rick requires an Apple Intelligence compatible Mac. macOS 27 alone does not make a Mac eligible."
        case .appleIntelligenceNotEnabled: "Enable Apple Intelligence in System Settings → Apple Intelligence & Siri, then check again."
        case .modelNotReady: "Apple may still be downloading or preparing the model. Check Apple Intelligence in System Settings, then try again."
        case .unavailable: "Check Apple Intelligence in System Settings and try again."
        }
    }
}

/// Everything the chat loop needs to know about a `LanguageModel`.
public struct LocalBackend: Sendable {
    public var model: any LanguageModel
    public var contextSize: Int
    /// Why the model cannot answer right now, or nil.
    public var unavailableReason: String?
    /// Tokens the model will see for these entries and tool definitions.
    public var tokenCount: @Sendable ([Transcript.Entry], [any Tool]) async throws -> Int

    public init(model: any LanguageModel, contextSize: Int, unavailableReason: String? = nil,
                tokenCount: @escaping @Sendable ([Transcript.Entry], [any Tool]) async throws -> Int) {
        self.model = model; self.contextSize = contextSize; self.unavailableReason = unavailableReason; self.tokenCount = tokenCount
    }
    public var supportsImages: Bool { model.capabilities.contains(.vision) }
    public var reasons: Bool { model.capabilities.contains(.reasoning) }

    public static var apple: LocalBackend {
        let model = SystemLanguageModel.default
        let status = AppleSystemModel.status
        return LocalBackend(model: model, contextSize: status.isAvailable ? model.contextSize : 0,
                            unavailableReason: status.isAvailable ? nil : status.detail) { entries, tools in
            try await model.tokenCount(for: entries) + (tools.isEmpty ? 0 : model.tokenCount(for: tools))
        }
    }
}

public enum AppleSystemModel {
    public static let identifier = "apple.system.on-device"
    public static var status: LocalModelStatus {
        switch SystemLanguageModel.default.availability {
        case .available: .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: .deviceNotEligible
            case .appleIntelligenceNotEnabled: .appleIntelligenceNotEnabled
            case .modelNotReady: .modelNotReady
            @unknown default: .unavailable
            }
        }
    }
    public static var supportsImages: Bool { SystemLanguageModel.default.capabilities.contains(.vision) }
    public static var modelName: String { SystemLanguageModel.default.variant.displayName }
    public static var contextSize: Int { SystemLanguageModel.default.contextSize }
}

/// Streams a chat turn from any FoundationModels `LanguageModel`: Apple's system model or an MLX one.
public struct FoundationChatModel: ChatModel {
    private let backend: LocalBackend
    private let tools: [any Tool]
    private let trace: ToolTrace
    private let generation = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    public init(backend: LocalBackend = .apple, tools: [any Tool] = [], trace: ToolTrace = ToolTrace()) {
        self.backend = backend; self.tools = tools; self.trace = trace
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            // Once a tool has run, a context retry would replay its side effects.
            let toolStarted = OSAllocatedUnfairLock(initialState: false)
            // Steps ride the same stream as the text, so a step never overtakes the text before it.
            trace.attach { event in
                if case .started = event { toolStarted.withLock { $0 = true } }
                continuation.yield(.toolStep(event))
            }
            let task = Task {
                var stage = "prepare the request"
                do {
                    if let reason = backend.unavailableReason { throw ChatError.unavailable(reason) }
                    let hasImages = request.messages.contains { $0.content.contains { if case .image = $0 { true } else { false } } }
                    if hasImages && !backend.supportsImages { throw ChatError.imagesUnavailable }
                    guard backend.contextSize > 128 else {
                        throw ChatError.unavailable("The local model couldn’t report its context size. Check Apple Intelligence in System Settings and try again.")
                    }
                    let prepared = try LocalTranscript.prepare(request)
                    var history = prepared.history
                    let replyBudget = Self.replyBudget(requested: request.maxTokens + (backend.reasons ? Self.reasoningAllowance : 0), contextSize: backend.contextSize)
                    var trimmed = false
                    do {
                        stage = "measure the conversation"
                        // Tool definitions cost the same in every count, and the Apple model re-counts them each time (1 to 2 s).
                        let fixed = prepared.instructions + [prepared.promptEntry]
                        let toolTokens = tools.isEmpty ? 0 : try await max(backend.tokenCount(fixed, tools) - backend.tokenCount(fixed, []), 0)
                        let fitted = try await LocalTranscript.fitting(history, limit: backend.contextSize - replyBudget - 64) { kept in
                            try Task.checkCancellation()
                            return try await backend.tokenCount(prepared.instructions + kept + [prepared.promptEntry], []) + toolTokens
                        }
                        trimmed = fitted.count < history.count
                        history = fitted
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as ChatError { throw error }
                    catch {
                        // Some macOS 27 builds advertise vision but fail when tokenizing
                        // image prompts. Let native generation enforce its exact context
                        // limit instead. No alternate model or estimated token count.
                        guard hasImages else { throw error }
                    }
                    if trimmed { continuation.yield(.contextTrimmed) }
                    let options = GenerationOptions(maximumResponseTokens: replyBudget)
                    while true {
                        try Task.checkCancellation()
                        let session = LanguageModelSession(model: backend.model, tools: tools, transcript: Transcript(entries: prepared.instructions + history))
                        var outputTokens = 0
                        var emittedText = false
                        var thinking = ""
                        stage = "generate a response"
                        do {
                            for try await snapshot in session.streamResponse(to: prepared.prompt, options: options) {
                                try Task.checkCancellation()
                                if backend.reasons {
                                    let latest = LocalTranscript.reasoning(in: snapshot.transcriptEntries)
                                    if latest != thinking { thinking = latest; continuation.yield(.thinkingSnapshot(latest)) }
                                }
                                continuation.yield(.textSnapshot(snapshot.content))
                                emittedText = emittedText || !snapshot.content.isEmpty
                                outputTokens = snapshot.usage.output.totalTokenCount
                            }
                            try Task.checkCancellation()
                            continuation.yield(.stop(outputTokens >= replyBudget ? .maxTokens : .endTurn))
                            break
                        } catch LanguageModelError.contextSizeExceeded {
                            if toolStarted.withLock({ $0 }) { throw ChatError.contextExhaustedMidTask }
                            guard !emittedText, !history.isEmpty else { throw ChatError.contextTooLarge }
                            history = LocalTranscript.droppingOldestTurn(history)
                            continuation.yield(.contextTrimmed)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError { continuation.finish(throwing: CancellationError()) }
                catch let error as ChatError { continuation.finish(throwing: error) }
                catch { continuation.finish(throwing: ChatError.systemFailure(stage: stage, detail: error.localizedDescription)) }
            }
            generation.withLock { $0 = task }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func finished() async { await generation.withLock { $0 }?.value }

    /// Reasoning tokens count against the response budget, so thinking models get room for both.
    static let reasoningAllowance = 2048

    static func replyBudget(requested: Int, contextSize: Int) -> Int {
        min(max(128, requested), max(128, contextSize / 2))
    }
}

/// Rebuild typed roles and multimodal prompts when continuing or retrying history.
/// Never concatenate previous turns into the instruction channel.
struct LocalTranscript {
    let instructions: [Transcript.Entry]
    let history: [Transcript.Entry]
    let prompt: Prompt
    let promptEntry: Transcript.Entry

    static func prepare(_ request: ModelRequest) throws -> LocalTranscript {
        guard let latest = request.messages.last, latest.role == .user else {
            throw ChatError.invalidRequest("A local chat request must end with your message.")
        }
        let instructions: [Transcript.Entry] = request.system.isEmpty ? [] : [
            .instructions(.init(segments: [.text(.init(content: request.system))], toolDefinitions: []))
        ]
        var history: [Transcript.Entry] = []
        for message in request.messages.dropLast() {
            let segments = try segments(for: message.content)
            guard !segments.isEmpty else { continue }
            switch message.role {
            case .user: history.append(.prompt(.init(segments: segments)))
            case .assistant: history.append(.response(.init(segments: segments)))
            case .system, .tool: continue
            }
        }
        let prompt = try prompt(for: latest.content)
        let promptEntry = Transcript.Entry.prompt(.init(segments: try segments(for: latest.content)))
        return LocalTranscript(instructions: instructions, history: history, prompt: prompt, promptEntry: promptEntry)
    }

    /// The reasoning text a response has produced so far, one paragraph per tool round.
    static func reasoning(in entries: some Sequence<Transcript.Entry>) -> String {
        entries.compactMap { entry -> String? in
            guard case .reasoning(let reasoning) = entry else { return nil }
            let text = reasoning.segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }.joined()
            return text.isEmpty ? nil : text
        }.joined(separator: "\n\n")
    }

    /// The longest suffix of `history`, starting at a user turn, whose `count` is within `limit` tokens.
    /// Counting is slow, so sizes are estimated: one count of everything, one of nothing, then a binary
    /// search over turn starts with each turn weighted by its text length. One count checks the estimate,
    /// and a miss falls back to a binary search on real counts. O(n) to weigh, O(log n) counts.
    static func fitting(_ history: [Transcript.Entry], limit: Int,
                        count: ([Transcript.Entry]) async throws -> Int) async throws -> [Transcript.Entry] {
        let everything = try await count(history)
        if everything <= limit { return history }
        guard !history.isEmpty else { throw ChatError.contextTooLarge }
        let fixed = try await count([])
        guard fixed <= limit else { throw ChatError.contextTooLarge }
        // Cut points: the start of each later user turn, then the end (drop everything).
        let cuts = history.indices.dropFirst().filter { if case .prompt = history[$0] { true } else { false } } + [history.count]
        var suffixWeight = [Int](repeating: 0, count: history.count + 1)
        for index in history.indices.reversed() { suffixWeight[index] = suffixWeight[index + 1] + weight(history[index]) }
        let share = Double(everything - fixed) / Double(suffixWeight[0])
        var (low, high) = (0, cuts.count - 1)
        while low < high {
            let mid = (low + high) / 2
            if fixed + Int(share * Double(suffixWeight[cuts[mid]])) <= limit { high = mid } else { low = mid + 1 }
        }
        let estimated = Array(history[cuts[high]...])
        if estimated.isEmpty { return estimated }
        if try await count(estimated) <= limit { return estimated }
        low = high
        high = cuts.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if try await count(Array(history[cuts[mid]...])) <= limit { high = mid } else { low = mid }
        }
        return Array(history[cuts[high]...])
    }

    /// Characters stand in for tokens; an attachment weighs about as much as a long paragraph.
    private static func weight(_ entry: Transcript.Entry) -> Int {
        let segments: [Transcript.Segment]
        switch entry {
        case .prompt(let prompt): segments = prompt.segments
        case .response(let response): segments = response.segments
        default: return 16
        }
        return segments.reduce(16) { total, segment in
            if case .text(let text) = segment { total + text.content.utf8.count } else { total + 3000 }
        }
    }

    static func droppingOldestTurn(_ entries: [Transcript.Entry]) -> [Transcript.Entry] {
        guard !entries.isEmpty else { return [] }
        // Remove the earliest prompt and its answer together; retain a user-led suffix.
        var index = 1
        while index < entries.count {
            if case .prompt = entries[index] { break }
            index += 1
        }
        return Array(entries.dropFirst(index))
    }
    static func image(_ source: ImageSource) throws -> CGImage {
        guard let data = Data(base64Encoded: source.base64Data),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ChatError.invalidImage }
        return image
    }
    static func segments(for content: [ContentBlock]) throws -> [Transcript.Segment] {
        try content.compactMap { block in
            switch block {
            case .text(let text): return text.isEmpty ? nil : .text(.init(content: text))
            case .image(let source): return .attachment(.init(content: .image(.init(try image(source)))))
            case .thinking, .tool, .failure: return nil
            }
        }
    }
    static func prompt(for content: [ContentBlock]) throws -> Prompt {
        let parts: [Prompt] = try content.compactMap { block in
            switch block {
            case .text(let text): return Prompt(text)
            case .image(let source): return Prompt(FoundationModels.Attachment(try image(source)))
            case .thinking, .tool, .failure: return nil
            }
        }
        guard !parts.isEmpty else { throw ChatError.invalidRequest("Enter a message or attach a file.") }
        return Prompt(parts)
    }
}
