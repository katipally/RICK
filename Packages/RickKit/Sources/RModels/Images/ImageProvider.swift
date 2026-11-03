import Foundation
import ImagePlayground
import RChat
import RTools

/// Where a picture is made. The three cloud ones answer with the user's own key and need their OK first; Apple's runs on this Mac.
public enum ImageProvider: String, CaseIterable, Sendable {
    case openai, google, openrouter, apple

    public var cloud: CloudProvider? {
        switch self {
        case .openai: .openai
        case .google: .google
        case .openrouter: .openrouter
        case .apple: nil
        }
    }

    /// Only a fallback for when the provider's own list cannot be read. Newest first; the first is the default.
    /// Sources: developers.openai.com images reference and aistudio.google.com image-generation docs, 2026-11-02. Apple's are the style names of `ImagePlaygroundStyle`.
    public var models: [String] {
        switch self {
        case .openai: ["gpt-image-2", "gpt-image-1.5", "gpt-image-1", "gpt-image-1-mini"]
        case .google: ["gemini-nano-banana-2.1", "gemini-3.1-flash-image", "gemini-3.1-flash-lite-image", "gemini-3-pro-image"]
        case .openrouter: ["google/gemini-3.1-flash-image", "google/gemini-2.5-flash-image"]
        case .apple: ["illustration", "animation", "sketch", "emoji"]
        }
    }
    public var defaultModel: String { models[0] }

    /// Whether a turn can be handed this provider's drawing tool: a cloud one needs the user's OK and a saved key, Apple's needs Image Playground on this Mac.
    public func isOffered(consent: ConsentLedger, keyed: Set<CloudProvider>) -> Bool {
        guard let cloud else { return ImagePlaygroundViewController.isAvailable }
        return consent.granted(cloud) && keyed.contains(cloud)
    }
}

public enum ImageGenerators {
    /// A generator for `provider` and `model` (empty means the provider's default). Consent and the key are checked at every request, as for chat,
    /// so a withdrawn consent or a replaced key applies at once.
    public static func make(provider: ImageProvider, model: String, consent: ConsentLedger, keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared) -> any ImageGenerating {
        let model = model.isEmpty ? provider.defaultModel : model
        guard let cloud = provider.cloud else { return AppleImageGenerator(style: model) }
        let transport = CloudTransport(session: session) {
            guard consent.granted(cloud) else { throw CloudBlock.noConsent(cloud) }
            guard let key = try keychain.read(cloud.rawValue), !key.isEmpty else { throw CloudBlock.noKey(cloud) }
            return key
        }
        switch provider {
        case .openai: return OpenAIImageGenerator(transport: transport, modelID: model)
        case .google: return GeminiImageGenerator(transport: transport, modelID: model)
        case .openrouter: return OpenRouterImageGenerator(transport: transport, modelID: model)
        case .apple: return AppleImageGenerator(style: model)
        }
    }
}

/// The request and reply plumbing the three cloud backends share. The key is read from the transport and scrubbed from any error.
enum ImageHTTP {
    static func auth(_ provider: CloudProvider, key: String) -> (name: String, value: String) {
        provider == .google ? ("x-goog-api-key", key) : ("Authorization", "Bearer \(key)")
    }

    /// POSTs `body` as JSON, or GETs when it is nil, and returns the JSON object of a 2xx reply.
    static func send(_ url: URL, body: [String: Any]?, timeout: TimeInterval, provider: CloudProvider, transport: CloudTransport) async throws -> [String: Any] {
        let key = try transport.apiKey()
        var http = URLRequest(url: url, timeoutInterval: timeout)
        let header = auth(provider, key: key)
        http.setValue(header.value, forHTTPHeaderField: header.name)
        if let body {
            http.httpMethod = "POST"
            http.httpBody = try JSONSerialization.data(withJSONObject: body)
            http.setValue("application/json", forHTTPHeaderField: "content-type")
        }
        let (data, response) = try await transport.session.data(for: http)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(status), let object else {
            let retry = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after").flatMap(Int.init).map { Duration.seconds($0) }
            let message = ((object?["error"] as? [String: Any])?["message"] as? String) ?? String(decoding: data.prefix(400), as: UTF8.self)
            throw HTTPFailure(status: status, retryAfter: retry, message: CloudTransport.scrub(message, key: key))
        }
        // OpenRouter reports some failures inside a 200.
        if let error = object["error"] as? [String: Any] {
            throw HTTPFailure(status: error["code"] as? Int ?? 502, message: CloudTransport.scrub(error["message"] as? String ?? "", key: key))
        }
        return object
    }

    static let generationTimeout: TimeInterval = 180

    /// What the bytes are, since a provider's own label can be missing or wrong. O(1).
    static func image(_ data: Data) -> GeneratedImage? {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return GeneratedImage(data: data, mediaType: "image/png") }
        if head.starts(with: [0xFF, 0xD8]) { return GeneratedImage(data: data, mediaType: "image/jpeg") }
        if head.count == 12, head.starts(with: Array("RIFF".utf8)), Array(head[8...]) == Array("WEBP".utf8) { return GeneratedImage(data: data, mediaType: "image/webp") }
        return nil
    }

    static func image(base64: String?) throws -> GeneratedImage {
        guard let base64, let data = Data(base64Encoded: base64), let image = image(data) else {
            throw HTTPFailure(status: 502, message: "The provider sent no usable picture.")
        }
        return image
    }
}
