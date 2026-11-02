import Foundation
import FoundationModels
import RChat

/// A third party that answers with the user's own API key.
public enum CloudProvider: String, CaseIterable, Sendable, Identifiable {
    case anthropic, google
    public var id: String { rawValue }
    public var company: String { self == .anthropic ? "Anthropic" : "Google" }
    public var host: String { self == .anthropic ? "api.anthropic.com" : "generativelanguage.googleapis.com" }
    /// Newest and most capable first; the first is the default.
    public var models: [String] {
        switch self {
        case .anthropic: ["claude-fable-5-1", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
        case .google: ["gemini-4-argon", "gemini-3.8-flash", "gemini-3.5-flash-lite"]
        }
    }
    public var defaultModel: String { models[0] }
    /// What the person agrees to before the first request, named for what it sends and to whom.
    public var disclosure: String {
        "Rick will send your messages, the text of files, pages and tool results it reads, and screenshots it takes while working on your request to \(company) (\(host)), using your own API key. \(company) handles that data under its own terms and privacy policy, not Apple’s. Nothing is sent until you agree, and you can withdraw at any time."
    }
    public static let keychain = Keychain(service: "com.rick.provider-keys")
}

/// Why a reply is not coming from the model the user asked for, or what a missing piece blocks.
enum CloudBlock {
    static func noKey(_ provider: CloudProvider) -> ChatError { .unavailable("\(provider.company) has no API key yet. Add one in Settings, Models.") }
    static func noConsent(_ provider: CloudProvider) -> ChatError { .unavailable("Rick needs your OK before sending anything to \(provider.company). Review it in Settings, Models.") }
}

/// Lets a stream of any size be read and a request body be made from a transcript without provider-specific code.
enum Wire {
    static func text(_ segments: [Transcript.Segment]) -> String {
        segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }.joined()
    }

    /// Screenshots and attached images, shrunk to `limits`. An image that cannot be made to fit is left out.
    static func images(_ segments: [Transcript.Segment], limits: ImageLimits) -> [WireImage] {
        segments.compactMap { segment in
            guard case .attachment(let attachment) = segment, case .image(let image) = attachment.content else { return nil }
            return CloudImage.encode(image.cgImage, limits: limits)
        }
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
            @unknown default: break
            }
        }
        return Int(total)
    }
    static let imageTokens = 1_600.0
}
