import Foundation
import FoundationModels
import RChat

/// How a provider's HTTP API is spoken. MiniMax answers the Anthropic one and most others answer OpenAI's Chat Completions.
public enum CloudWire: Sendable { case anthropic, google, openAIChat }

/// A third party that answers with the user's own API key.
public enum CloudProvider: String, CaseIterable, Sendable, Identifiable {
    case anthropic, google, openai, minimax, openrouter, custom
    public var id: String { rawValue }
    public var company: String {
        switch self {
        case .anthropic: "Anthropic"
        case .google: "Google"
        case .openai: "OpenAI"
        case .minimax: "MiniMax"
        case .openrouter: "OpenRouter"
        case .custom: "Custom server"
        }
    }
    public var wire: CloudWire {
        switch self {
        case .anthropic, .minimax: .anthropic
        case .google: .google
        case .openai, .openrouter, .custom: .openAIChat
        }
    }
    /// The API root requests go under, or nil when the person enters it (`custom`).
    public var defaultBaseURL: URL? {
        switch self {
        case .anthropic: URL(string: "https://api.anthropic.com")
        case .google: URL(string: "https://generativelanguage.googleapis.com")
        case .openai: URL(string: "https://api.openai.com/v1")
        case .minimax: URL(string: "https://api.minimax.io/anthropic")
        case .openrouter: URL(string: "https://openrouter.ai/api/v1")
        case .custom: nil
        }
    }
    /// A server on this Mac, such as Ollama or LM Studio, usually has no key.
    public var keyRequired: Bool { self != .custom }

    /// The root a request goes to: the entered address for `custom`, otherwise the provider's own. An entered address needs a host and no
    /// credentials, and is https unless it is on this Mac or its network, so a key never crosses the internet in the clear.
    public func baseURL(entered text: String?) -> URL? {
        guard self == .custom else { return defaultBaseURL }
        return try? address(text).get()
    }
    /// What to tell the person about an entered address that cannot be used, or nil when it can be or nothing was entered.
    public func addressProblem(entered text: String?) -> String? {
        guard self == .custom, text?.allSatisfy(\.isWhitespace) == false, case .failure(let problem) = address(text) else { return nil }
        return problem.rawValue
    }
    private enum AddressProblem: String, Error {
        case malformed = "Enter a full address, such as http://localhost:11434/v1."
        case cleartext = "Use https for servers outside your network."
    }
    private func address(_ text: String?) -> Result<URL, AddressProblem> {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host(), url.user == nil, url.password == nil else { return .failure(.malformed) }
        return scheme == "https" || Self.isOnNetwork(host) ? .success(url) : .failure(.cleartext)
    }
    /// Loopback, `.local` and private addresses: the places a server is reachable only from this Mac or its own network.
    static func isOnNetwork(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let a = withUnsafeBytes(of: &v4) { Array($0) }
            return a[0] == 10 || a[0] == 127 || a[0] == 172 && (16...31).contains(a[1]) || a[0] == 192 && a[1] == 168 || a[0] == 169 && a[1] == 254
        }
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }
        return b[0] & 0xFE == 0xFC || b[0] == 0xFE && b[1] & 0xC0 == 0x80
    }
    public func host(entered text: String?) -> String { baseURL(entered: text)?.host() ?? defaultBaseURL?.host() ?? "the server address you enter" }
    public var host: String { host(entered: nil) }

    /// Only a fallback for when the provider's own list cannot be read. Newest and most capable first; the first is the default.
    /// OpenAI's GPT-6 models take tool calls only on the Responses API, so the Chat Completions default is the GPT-5.6 line. Source: developers.openai.com model pages, 2026-11-02.
    public var models: [String] {
        switch self {
        case .anthropic: ["claude-fable-5-1", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
        case .google: ["gemini-4-argon", "gemini-3.8-flash", "gemini-3.5-flash-lite"]
        case .openai: ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"]
        case .minimax: ["MiniMax-M3", "MiniMax-M3.1-Flash", "MiniMax-M2.7"]
        case .openrouter: ["anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol", "google/gemini-3.8-flash", "deepseek/deepseek-v4-pro"]
        case .custom: []
        }
    }
    /// Empty for `custom`, which has no model until the person picks one from their server.
    public var defaultModel: String { models.first ?? "" }
    /// The window assumed until a listing says otherwise. A server the person runs is usually small (Ollama starts at 4k to 32k by memory, per docs.ollama.com); the compactor handles the rest.
    var defaultContextTokens: Int { self == .custom ? 8_192 : ModelRouter.cloudContextTokens }
    /// What the person agrees to before the first request, named for what it sends and to whom.
    public func disclosure(entered text: String?) -> String {
        let address = host(entered: text), owner = self == .custom ? "That server" : company
        return "Rick will send your messages, the text of files, pages and tool results it reads, and screenshots it takes while working on your request to \(company) (\(address))\(keyRequired ? ", using your own API key" : ""). \(owner) handles that data under its own terms and privacy policy, not Apple’s. Nothing is sent until you agree, and you can withdraw at any time."
    }
    public var disclosure: String { disclosure(entered: nil) }
    public static let keychain = Keychain(service: "com.rick.provider-keys")
}

/// Why a reply is not coming from the model the user asked for, or what a missing piece blocks.
enum CloudBlock {
    static func noKey(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no API key yet. Add one in Settings, Models.") }
    static func noConsent(_ provider: CloudProvider) -> ChatError { .unavailable("Rick needs your OK before sending anything to \(provider.company). Review it in Settings, Models.") }
    static func noAddress(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no server address yet. Add one in Settings, Models.") }
    static func noModel(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no model chosen yet. Pick one in Settings, Models.") }
}

/// One piece of a message in the order it was typed.
enum WireBlock: Equatable { case text(String), image(WireImage) }

/// Lets a stream of any size be read and a request body be made from a transcript without provider-specific code.
enum Wire {
    static func text(_ segments: [Transcript.Segment]) -> String {
        segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }.joined()
    }

    /// Text and images in typed order. Adjacent text is joined, so an image that cannot be made to fit does not split its neighbours,
    /// and a run of only whitespace is left out.
    static func blocks(_ segments: [Transcript.Segment], limits: ImageLimits) -> [WireBlock] {
        var blocks: [WireBlock] = [], run = ""
        func endRun() {
            if !run.allSatisfy(\.isWhitespace) { blocks.append(.text(run)) }
            run = ""
        }
        for segment in segments {
            switch segment {
            case .text(let text): run += text.content
            case .attachment(let attachment):
                guard case .image(let image) = attachment.content, let wire = CloudImage.encode(image.cgImage, limits: limits) else { continue }
                endRun()
                blocks.append(.image(wire))
            default: continue
            }
        }
        endRun()
        return blocks
    }

    static func imageCount(_ entries: some Sequence<Transcript.Entry>) -> Int {
        func count(_ segments: [Transcript.Segment]) -> Int { segments.filter { if case .attachment(let a) = $0, case .image = a.content { true } else { false } }.count }
        return entries.reduce(0) { total, entry in
            switch entry {
            case .prompt(let item): total + count(item.segments)
            case .response(let item): total + count(item.segments)
            case .toolOutput(let item): total + count(item.segments)
            default: total
            }
        }
    }

    static func object(_ content: GeneratedContent) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(content.jsonString.utf8), options: .fragmentsAllowed)) ?? [String: Any]()
    }

    static func schema(_ definition: Transcript.ToolDefinition) -> Any {
        (try? JSONEncoder().encode(definition.parameters)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? ["type": "object"]
    }

    /// Tokens a request will probably cost, from characters. The provider counts exactly; this only decides when to compact.
    static func estimate(_ entries: [Transcript.Entry], _ tools: [any Tool]) -> Int {
        func size(_ segments: [Transcript.Segment]) -> Double {
            segments.reduce(0) { total, segment in
                switch segment {
                case .text(let text): total + Double(text.content.utf8.count) / 3.5
                case .structure(let structure): total + Double(structure.content.jsonString.utf8.count) / 3.5
                default: total + imageTokens
                }
            }
        }
        var total = tools.reduce(0.0) { $0 + Double(((try? JSONEncoder().encode($1.parameters).count) ?? 0) + $1.description.utf8.count + $1.name.utf8.count) / 3.5 }
        for entry in entries {
            switch entry {
            case .instructions(let item): total += size(item.segments)
            case .prompt(let item): total += size(item.segments)
            case .response(let item): total += size(item.segments)
            case .reasoning(let item): total += size(item.segments)
            case .toolOutput(let item): total += size(item.segments)
            case .toolCalls(let calls): total += calls.reduce(0) { $0 + Double($1.arguments.jsonString.utf8.count + $1.toolName.utf8.count) / 3.5 }
            case .data: break
            @unknown default: break
            }
        }
        return Int(total)
    }
    static let imageTokens = 1_600.0
}
