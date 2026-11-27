import CryptoKit
import RHome
import Foundation
import FoundationModels
import RChat

/// How a provider's HTTP API is spoken. MiniMax answers the Anthropic one and most others answer OpenAI's Chat Completions.
public enum CloudWire: Sendable { case anthropic, google, openAIChat, openAIResponses }

/// What differs between providers besides the id, so a new provider is one row here.
struct ProviderProfile: Sendable {
    /// How long a wire that sends nothing before its first chunk may stay silent: `keepAlive` pings at once, so a late first line is a stall; `silent` is cut off only at its quickest thinking level, and later; `none` is never cut off.
    enum Stall: Sendable { case keepAlive, silent, none }
    var company: String
    var wire: CloudWire
    var baseURL: URL?
    var keyRequired = true
    var quirks = OpenAIQuirks()
    var dialect = AnthropicDialect.anthropic
    /// Whether the provider bills a one hour cache write, so a long conversation may use it.
    var longCache = false
    var stall: Stall
}

/// A third party that answers with the user's own API key.
public enum CloudProvider: String, CaseIterable, Sendable, Identifiable {
    case anthropic, google, openai, minimax, openrouter, custom
    public var id: String { rawValue }
    var profile: ProviderProfile { Self.profiles[self]! }
    private static let profiles: [CloudProvider: ProviderProfile] = [
        .anthropic: ProviderProfile(company: "Anthropic", wire: .anthropic, baseURL: URL(string: "https://api.anthropic.com"), longCache: true, stall: .keepAlive),
        .google: ProviderProfile(company: "Google", wire: .google, baseURL: URL(string: "https://generativelanguage.googleapis.com"), stall: .silent),
        .openai: ProviderProfile(company: "OpenAI", wire: .openAIChat, baseURL: URL(string: "https://api.openai.com/v1"), quirks: .openAI, stall: .silent),
        .minimax: ProviderProfile(company: "MiniMax", wire: .anthropic, baseURL: URL(string: "https://api.minimax.io/anthropic"), dialect: .minimax, longCache: true, stall: .silent),
        .openrouter: ProviderProfile(company: "OpenRouter", wire: .openAIChat, baseURL: URL(string: "https://openrouter.ai/api/v1"), quirks: OpenAIQuirks(effortObject: true, cachesAnthropic: true), longCache: true, stall: .keepAlive),
        .custom: ProviderProfile(company: "Custom server", wire: .openAIChat, baseURL: nil, keyRequired: false, stall: .none),
    ]
    public var company: String { profile.company }
    /// Whether the provider searches deferred tools itself, so the tool list can stay the same bytes while the model finds more tools.
    public var searchesToolsItself: Bool { profile.wire == .anthropic && profile.dialect == .anthropic }
    public var wire: CloudWire { profile.wire }
    /// The API root requests go under, or nil when the person enters it (`custom`).
    public var defaultBaseURL: URL? { profile.baseURL }
    /// A server on this Mac, such as Ollama or LM Studio, usually has no key.
    public var keyRequired: Bool { profile.keyRequired }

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

    public var models: [String] { ModelCatalog.builtIn[self] ?? [] }
    /// The window assumed until a listing says otherwise.
    var defaultContextTokens: Int { self == .custom ? ModelCatalog.customContextTokens : ModelRouter.cloudContextTokens }
    /// What the person agrees to before the first request, named for what it sends and to whom.
    public func disclosure(entered text: String?) -> String {
        let address = host(entered: text), owner = self == .custom ? "That server" : company
        return "Rick will send your messages, the text of files, pages and tool results it reads, and screenshots it takes while working on your request to \(company) (\(address))\(keyRequired ? ", using your own API key" : ""). \(owner) handles that data under its own terms and privacy policy, not Apple’s. Nothing is sent until you agree, and you can withdraw at any time."
    }
    public var disclosure: String { disclosure(entered: nil) }
    public static let keychain = Keychain.keys(service: "com.katipally.rick.provider-keys")
}

/// Why a reply is not coming from the model the user asked for, or what a missing piece blocks.
enum CloudBlock {
    /// Where the Mac app keeps these settings; the phone has one Settings screen.
    #if os(macOS)
    private static let place = "Settings, Brain"
    #else
    private static let place = "Settings"
    #endif
    static func noKey(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no API key yet. Add one in \(place).") }
    static func noConsent(_ provider: CloudProvider) -> ChatError { .unavailable("Rick needs your OK before sending anything to \(provider.company). Review it in \(place).") }
    static func noAddress(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no server address yet. Add one in \(place).") }
    static func noModel(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no model chosen yet. Pick one in \(place).") }
}

/// One piece of a message in the order it was typed.
enum WireBlock: Equatable { case text(String), image(WireImage) }

/// Lets a stream of any size be read and a request body be made from a transcript without provider-specific code.
enum Wire {
    /// A reply that ran into the output limit keeps its words and says so. A tool call cut off mid-arguments is a failed round instead, which the loop retries, so a half call never runs.
    static let cutOffInToolCall = HTTPFailure(status: 502, message: "The reply hit the output limit in the middle of a tool call.")
    static func noteCutOff(_ channel: LanguageModelExecutorGenerationChannel, after entryID: String, hadText: Bool) async {
        let notice = String(localized: "Reply cut off at the length limit.", bundle: .module, comment: "Appended to a reply that stopped at the model's output token limit")
        await channel.send(.response(entryID: entryID, action: .appendText(hadText ? "\n\n" + notice : notice, tokenCount: 0)))
    }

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

    /// A replayed call's arguments. Throws instead of sending `{}`, which would re-send a real call with its arguments gone.
    static func object(_ content: GeneratedContent) throws -> Any {
        do { return try JSONSerialization.jsonObject(with: Data(content.jsonString.utf8), options: .fragmentsAllowed) }
        catch { throw ChatError.invalidRequest("A tool call's arguments could not be read back as JSON, so the request was not sent: \(error.localizedDescription)") }
    }

    /// A call's arguments as one JSON string with sorted keys, so a call is the same bytes on every turn, whatever order the model streamed its keys in and whether the copy was read back from the store.
    static func arguments(_ content: GeneratedContent) -> String {
        guard let value = try? JSONSerialization.jsonObject(with: Data(content.jsonString.utf8), options: .fragmentsAllowed),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) else { return content.jsonString }
        return String(decoding: data, as: UTF8.self)
    }

    /// The same key for the same system prompt, across launches, so OpenAI routes a conversation's rounds to the machine that holds its prefix. Source: developers.openai.com prompt-caching, 2026-11-15.
    static func cacheKey(_ system: [String]) -> String {
        "rick-" + SHA256.hash(data: Data(system.joined(separator: "\n\n").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A tool's schema, with every `required` list sorted: the framework's encoding of a schema does not promise an order for it, and the tools are the first bytes of the cached prefix. Throws instead of offering the tool with no parameters.
    static func schema(_ definition: Transcript.ToolDefinition) throws -> Any {
        do { return sortingRequired(try JSONSerialization.jsonObject(with: JSONEncoder().encode(definition.parameters))) }
        catch { throw ChatError.invalidRequest("The schema of the \(definition.name) tool could not be encoded, so the request was not sent: \(error.localizedDescription)") }
    }

    /// The schema a reply must fit, for a provider that enforces one. An object closes to the listed fields, which strict structured output requires.
    /// `limited` drops what Anthropic's structured output rejects: numeric, string and array-size bounds, patterns, and the framework's `x-order`. Source: platform.claude.com structured-outputs, 2026-11-22.
    static func replySchema(_ schema: GenerationSchema, limited: Bool = false) throws -> Any {
        do {
            let encoded = closing(sortingRequired(try JSONSerialization.jsonObject(with: JSONEncoder().encode(schema))))
            return limited ? droppingBounds(encoded) : encoded
        }
        catch { throw ChatError.invalidRequest("The shape asked of the reply could not be encoded, so the request was not sent: \(error.localizedDescription)") }
    }

    private static let unsupportedKeywords: Set<String> = ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf", "minLength", "maxLength", "pattern", "maxItems", "uniqueItems", "x-order"]

    /// `properties` and `$defs` map names to schemas, so their keys are names and stay even when one reads `pattern`.
    private static func droppingBounds(_ node: Any, namesKeys: Bool = false) -> Any {
        switch node {
        case var object as [String: Any]:
            if !namesKeys {
                unsupportedKeywords.forEach { object[$0] = nil }
                if let least = object["minItems"] as? Int, least > 1 { object["minItems"] = nil }
            }
            return object.reduce(into: [String: Any]()) { $0[$1.key] = droppingBounds($1.value, namesKeys: !namesKeys && ["properties", "$defs"].contains($1.key)) }
        case let list as [Any]: return list.map { droppingBounds($0) }
        default: return node
        }
    }

    private static func closing(_ node: Any) -> Any {
        switch node {
        case var object as [String: Any]:
            object = object.mapValues(closing)
            if object["properties"] != nil, object["additionalProperties"] == nil { object["additionalProperties"] = false }
            return object
        case let list as [Any]: return list.map(closing)
        default: return node
        }
    }

    private static func sortingRequired(_ node: Any) -> Any {
        switch node {
        case let object as [String: Any]:
            var sorted = object.mapValues(sortingRequired)
            if let required = object["required"] as? [String] { sorted["required"] = required.sorted() }
            return sorted
        case let list as [Any]: return list.map(sortingRequired)
        default: return node
        }
    }

    /// Tokens a request will probably cost, from characters. The provider counts exactly; this only decides when to compact.
    static func estimate(_ entries: [Transcript.Entry], _ tools: [any Tool], cache: TranscriptTokens = TranscriptTokens()) -> Int { cache.estimate(entries, tools) }
    static let imageTokens = 1_600.0
}

/// Estimates what a transcript costs, remembering the one expensive part: the JSON size of a tool call's arguments and of a structured segment.
/// Text is `utf8.count`, which is O(1), so a round costs O(new entries) once the earlier ones are remembered, not O(transcript).
/// Entries are append-only and a later entry means an earlier one is final, so only the last entry is measured fresh. One per backend, so a turn's rounds share it.
final class TranscriptTokens: Sendable {
    private static let core = Set(ToolDeferral.cloud)
    private struct Key: Hashable, Sendable { let id: String, isCall: Bool }
    private let jsonBytes = Memo<Key, Int>(limit: 2_048)
    /// True when the provider searches deferred tools itself: a tool outside the core list is in its context only once a search found it. Source: platform.claude.com tool-search-tool, 2026-11-18.
    private let defers: Bool

    init(deferring: Bool = false) { defers = deferring }

    /// Lookups that serialized arguments or content. Tests assert it to prove a repeated estimate serialized nothing.
    var serializations: Int { jsonBytes.misses }

    func estimate(_ entries: [Transcript.Entry], _ tools: [any Tool]) -> Int {
        let span = Perf.begin(.turnEstimate, "entries=\(entries.count) tools=\(tools.count)")
        defer { Perf.end(span) }
        func tokens(_ characters: Int) -> Double { RickLimits.Tokens.tokens(characters: Double(characters)) }
        func bytes(_ id: String, isCall: Bool, final: Bool, _ content: GeneratedContent) -> Int {
            final ? jsonBytes.value(for: Key(id: id, isCall: isCall)) { content.jsonString.utf8.count } : content.jsonString.utf8.count
        }
        let found = defers ? ServerBlock.discovered(in: entries) : []
        var total = tools.reduce(0.0) { $0 + (defers && !Self.core.contains($1.name) && !found.contains($1.name) ? 0 : tokens(ToolSchema.bytes(of: $1) + $1.description.utf8.count + $1.name.utf8.count)) }
        for (position, entry) in entries.enumerated() {
            let final = position < entries.count - 1
            func size(_ segments: [Transcript.Segment]) -> Double {
                segments.reduce(0) { total, segment in
                    switch segment {
                    case .text(let text): total + tokens(text.content.utf8.count)
                    case .structure(let structure): total + tokens(bytes(structure.id, isCall: false, final: final, structure.content))
                    default: total + Wire.imageTokens
                    }
                }
            }
            switch entry {
            case .instructions(let item): total += size(item.segments)
            case .prompt(let item): total += size(item.segments)
            case .response(let item): total += size(item.segments)
            case .reasoning(let item): total += size(item.segments)
            case .toolOutput(let item): total += size(item.segments)
            case .toolCalls(let calls): total += calls.reduce(0) { $0 + tokens(bytes($1.id, isCall: true, final: final, $1.arguments) + $1.toolName.utf8.count) }
            case .data: break
            @unknown default: break
            }
        }
        return Int(total)
    }
}
