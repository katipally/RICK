import CryptoKit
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
    /// Provider-specific sampling defaults; Apple's backend keeps the OS defaults.
    public var generationOptions: GenerationOptions

    public init(model: any LanguageModel, contextSize: Int, unavailableReason: String? = nil,
                generationOptions: GenerationOptions = GenerationOptions(),
                tokenCount: @escaping @Sendable ([Transcript.Entry], [any Tool]) async throws -> Int) {
        self.model = model; self.contextSize = contextSize; self.unavailableReason = unavailableReason; self.tokenCount = tokenCount
        self.generationOptions = generationOptions
    }
    public var supportsImages: Bool { model.capabilities.contains(.vision) }
    public var reasons: Bool { model.capabilities.contains(.reasoning) }
    public func options(maximumResponseTokens: Int) -> GenerationOptions {
        var options = generationOptions
        options.maximumResponseTokens = maximumResponseTokens
        return options
    }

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
            let subscription = trace.subscribe { event in
                if case .started = event { toolStarted.withLock { $0 = true } }
                continuation.yield(.toolStep(event))
            }
            let task = Task {
                defer { trace.unsubscribe(subscription) }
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
                    let replyBudget = Self.replyBudget(requested: request.maxTokens, contextSize: backend.contextSize, reasoning: backend.reasons)
                    var trimmed = false
                    do {
                        stage = "measure the conversation"
                        let fixed = prepared.instructions + [prepared.promptEntry]
                        let limit = backend.contextSize - replyBudget - 64
                        // The normal case needs one measurement, including tools. Only
                        // split fixed/tool costs when the conversation actually needs trimming.
                        let completeCount = try await backend.tokenCount(prepared.instructions + history + [prepared.promptEntry], tools)
                        if completeCount > limit {
                            guard !history.isEmpty else { throw ChatError.contextTooLarge }
                            let originalCount = history.count
                            let toolTokens = tools.isEmpty ? 0 : try await max(completeCount - backend.tokenCount(prepared.instructions + history + [prepared.promptEntry], []), 0)
                            let fixedWithTools = try await backend.tokenCount(fixed, []) + toolTokens
                            let fitted = try await LocalTranscript.fitting(history, limit: limit) { kept in
                                try Task.checkCancellation()
                                if kept.count == originalCount { return completeCount }
                                if kept.isEmpty { return fixedWithTools }
                                return try await backend.tokenCount(prepared.instructions + kept + [prepared.promptEntry], []) + toolTokens
                            }
                            trimmed = fitted.count < history.count
                            history = fitted
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as ChatError { throw error }
                    catch {
                        // Some macOS 27 builds advertise vision but fail when tokenizing
                        // image prompts. Let native generation enforce its exact context
                        // limit instead. No alternate model or estimated token count.
                        guard hasImages else { throw error }
                    }
                    if trimmed { continuation.yield(.contextTrimmed) }
                    let emitted = OSAllocatedUnfairLock(initialState: false)
                    let loop = TurnLoop(model: backend.model, tools: tools, options: backend.options(maximumResponseTokens: replyBudget), reasons: backend.reasons) { event in
                        if case .textSnapshot(let text) = event, !text.isEmpty { emitted.withLock { $0 = true } }
                        continuation.yield(event)
                    }
                    while true {
                        try Task.checkCancellation()
                        stage = "generate a response"
                        do {
                            let outcome = try await loop.run(history: prepared.instructions + history, prompt: prepared.prompt, promptEntry: prepared.promptEntry)
                            try Task.checkCancellation()
                            continuation.yield(.stop(outcome.outputTokens >= replyBudget ? .maxTokens : .endTurn))
                            break
                        } catch LanguageModelError.contextSizeExceeded {
                            if toolStarted.withLock({ $0 }) { throw ChatError.contextExhaustedMidTask }
                            guard !emitted.withLock({ $0 }), !history.isEmpty else { throw ChatError.contextTooLarge }
                            history = LocalTranscript.droppingOldestTurn(history)
                            continuation.yield(.contextTrimmed)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError { continuation.finish(throwing: CancellationError()) }
                catch let error as ChatError { continuation.finish(throwing: error) }
                catch { continuation.finish(throwing: ChatError.explaining(error, stage: stage)) }
            }
            generation.withLock { $0 = task }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func finished() async { await generation.withLock { $0 }?.value }

    /// Reasoning tokens count against the response budget, so thinking models get room for both.
    static let reasoningAllowance = 2048

    static func replyBudget(requested: Int, contextSize: Int, reasoning: Bool = false) -> Int {
        let limit = max(128, contextSize / 2)
        let answer = min(max(128, requested), limit)
        return answer + (reasoning ? min(reasoningAllowance, limit - answer) : 0)
    }
}

extension ChatError {
    /// Apple's typed failures as a next step the person can take. A tool's error arrives wrapped, so it is unwrapped first.
    static func explaining(_ error: Error, stage: String) -> ChatError {
        let call = error as? LanguageModelSession.ToolCallError
        let cause = call?.underlyingError ?? error
        if let chat = cause as? ChatError { return chat }
        let source = call.map { "while using \($0.tool.name)" } ?? "for this request"
        switch cause as? LanguageModelError {
        case .guardrailViolation?:
            return .modelDeclined("Apple’s on-device safety system blocked the content \(source). Rephrase the request, or try a different window or topic.")
        case .refusal?:
            return .modelDeclined("The local model declined to answer \(source). Rephrase the request or try a different topic.")
        case .rateLimited?:
            return .modelDeclined("The local model is rate limited right now. Wait a moment, then retry.")
        case .timeout?:
            return .modelDeclined("The local model took too long to respond. Retry, or shorten the request.")
        case .unsupportedLanguageOrLocale?:
            return .modelDeclined("The local model doesn’t support this language. Write in a supported language or change the language in System Settings → Apple Intelligence & Siri.")
        case .contextSizeExceeded?:
            return .contextTooLarge
        default:
            if let call { return .toolFailed(tool: call.tool.name, detail: cause.localizedDescription) }
            return .systemFailure(stage: stage, detail: cause.localizedDescription)
        }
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
            case .assistant: history += try assistantEntries(message.content)
            case .system, .tool: continue
            }
        }
        var latestSegments = try segments(for: latest.content)
        if !request.turnContext.isEmpty {
            latestSegments.append(.text(.init(content: "[Context from Rick for this message, not written by the user]\n" + request.turnContext)))
        }
        let prompt = try prompt(forSegments: latestSegments)
        let promptEntry = Transcript.Entry.prompt(.init(segments: latestSegments))
        return LocalTranscript(instructions: instructions, history: history, prompt: prompt, promptEntry: promptEntry)
    }

    /// An earlier reply as entries, tool steps in place. A stored step keeps only its one-line argument and result,
    /// so the replayed call carries that line; a step that never finished has no result and is left out.
    static func assistantEntries(_ content: [ContentBlock]) throws -> [Transcript.Entry] {
        var entries: [Transcript.Entry] = []
        var text: [ContentBlock] = []
        func flush() throws {
            let segments = try segments(for: text)
            text = []
            if !segments.isEmpty { entries.append(.response(.init(segments: segments))) }
        }
        for block in content {
            guard case .tool(let step) = block else { text.append(block); continue }
            guard step.status != .running else { continue }
            try flush()
            let arguments = step.argument.isEmpty ? GeneratedContent(properties: [:]) : GeneratedContent(properties: ["summary": step.argument])
            entries.append(.toolCalls(.init([.init(id: step.id, toolName: step.name, arguments: arguments)])))
            entries.append(.toolOutput(.init(id: step.id, toolName: step.name, segments: [.text(.init(content: step.result))])))
        }
        try flush()
        return entries
    }

    /// The reasoning text a response has produced so far, one paragraph per tool round.
    /// One pass with no intermediate arrays or joins. A lone text segment, the usual case, is returned as the
    /// transcript's own string with no copy, so a long stream costs O(entries + segments) per snapshot, not O(characters).
    static func reasoning(in entries: some Sequence<Transcript.Entry>) -> String {
        var result = ""
        for case .reasoning(let reasoning) in entries {
            var started = false
            for case .text(let text) in reasoning.segments where !text.content.isEmpty {
                if !started && !result.isEmpty { result += "\n\n" }
                started = true
                result += text.content
            }
        }
        return result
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
        case .toolOutput(let output): segments = output.segments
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
    /// Bound decoded pixels before allocating a full-resolution camera image.
    /// Stored attachments retain their original bytes; model input uses this preview.
    static let maximumImageDimension = 2048

    /// Every turn replays the conversation's images, and decoding them dominates preparing a request. Decoded
    /// pixels are cheap to recreate, so they get at most 1/64 of RAM, and NSCache also sheds them under pressure.
    /// NSCache is documented thread-safe; it is not marked Sendable.
    nonisolated(unsafe) private static let decoded: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = Int(ProcessInfo.processInfo.physicalMemory / 64)
        return cache
    }()

    /// A stored image is named by the SHA-256 of its bytes, so its name identifies its pixels. Only an inline
    /// payload has to be hashed, which costs far less than decoding it.
    static func image(_ source: ImageSource) throws -> CGImage {
        let key = (source.file ?? SHA256.hash(data: Data(source.base64Data.utf8)).map { String(format: "%02x", $0) }.joined()) as NSString
        if let image = decoded.object(forKey: key) { return image }
        let image = try decode(source)
        decoded.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    private static func decode(_ source: ImageSource) throws -> CGImage {
        guard let data = Data(base64Encoded: source.base64Data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), maximumImageDimension),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ChatError.invalidImage }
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
        try prompt(forSegments: segments(for: content))
    }

    private static func prompt(forSegments segments: [Transcript.Segment]) throws -> Prompt {
        let parts: [Prompt] = segments.compactMap { segment in
            switch segment {
            case .text(let text): return Prompt(text.content)
            case .attachment(let attachment):
                if case .image(let image) = attachment.content {
                    return Prompt(FoundationModels.Attachment(image.cgImage, orientation: image.orientation))
                }
                return nil
            default: return nil
            }
        }
        guard !parts.isEmpty else { throw ChatError.invalidRequest("Enter a message or attach a file.") }
        return Prompt(parts)
    }
}
