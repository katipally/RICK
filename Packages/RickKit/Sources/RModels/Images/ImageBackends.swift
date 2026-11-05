import Foundation
import RChat
import RTools

/// `POST /images/generations`. GPT image models always answer base64 and refuse `response_format`; the older DALL-E models need it asked for.
struct OpenAIImageGenerator: ImageGenerating {
    var transport: CloudTransport
    var modelID: String

    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage {
        let dalle = modelID.hasPrefix("dall-e")
        var body: [String: Any] = ["model": modelID, "prompt": prompt, "n": 1, "size": dalle ? "1024x1024" : Self.size(aspect)]
        if dalle { body["response_format"] = "b64_json" }
        let reply = try await ImageHTTP.send(CloudProvider.openai.defaultBaseURL!.appending(components: "images", "generations"), body: body,
                                             timeout: ImageHTTP.generationTimeout, provider: .openai, transport: transport)
        return try ImageHTTP.image(base64: (reply["data"] as? [[String: Any]])?.first?["b64_json"] as? String)
    }

    static func size(_ aspect: ImageAspect) -> String {
        switch aspect {
        case .square: "1024x1024"
        case .landscape: "1536x1024"
        case .portrait: "1024x1536"
        }
    }
}

/// `generateContent` on an image model, asking for an image back. The picture is an `inlineData` part.
struct GeminiImageGenerator: ImageGenerating {
    var transport: CloudTransport
    var modelID: String

    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage {
        let body: [String: Any] = ["contents": [["role": "user", "parts": [["text": prompt]]]],
                                   "generationConfig": ["responseModalities": ["IMAGE"], "imageConfig": ["aspectRatio": aspect.ratio]]]
        let reply = try await ImageHTTP.send(CloudProvider.google.defaultBaseURL!.appending(components: "v1beta", "models", "\(modelID):generateContent"), body: body,
                                             timeout: ImageHTTP.generationTimeout, provider: .google, transport: transport)
        if let block = (reply["promptFeedback"] as? [String: Any])?["blockReason"] as? String {
            throw ChatError.modelDeclined(String(localized: "Gemini declined this picture (\(block)). Rephrase the description, or switch models.", bundle: .module, comment: "Chat error banner"))
        }
        let candidate = (reply["candidates"] as? [[String: Any]])?.first
        let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        if let data = parts.lazy.compactMap({ ($0["inlineData"] ?? $0["inline_data"]) as? [String: Any] }).first?["data"] as? String { return try ImageHTTP.image(base64: data) }
        let said = parts.compactMap { $0["text"] as? String }.joined(separator: " ")
        let finish = candidate?["finishReason"] as? String ?? "no reason given"
        throw ChatError.modelDeclined(String(localized: "Gemini made no picture (\(finish)). \(said)", bundle: .module, comment: "Chat error banner").trimmingCharacters(in: .whitespaces))
    }
}

/// Chat completions with `modalities`, non-streaming. The picture is a data URL in `message.images`.
struct OpenRouterImageGenerator: ImageGenerating {
    var transport: CloudTransport
    var modelID: String

    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage {
        do { return try await request(prompt, aspect, modalities: ["image", "text"]) }
        catch let failure as HTTPFailure where failure.status == 400 && failure.message.localizedCaseInsensitiveContains("modalit") {
            // Models that only draw (FLUX and the like) refuse text as an output.
            return try await request(prompt, aspect, modalities: ["image"])
        }
    }

    private func request(_ prompt: String, _ aspect: ImageAspect, modalities: [String]) async throws -> GeneratedImage {
        let body: [String: Any] = ["model": modelID, "messages": [["role": "user", "content": prompt]], "modalities": modalities, "stream": false,
                                   "image_config": ["aspect_ratio": aspect.ratio]]
        let reply = try await ImageHTTP.send(CloudProvider.openrouter.defaultBaseURL!.appending(components: "chat", "completions"), body: body,
                                             timeout: ImageHTTP.generationTimeout, provider: .openrouter, transport: transport)
        let message = (reply["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        let url = ((message?["images"] as? [[String: Any]])?.first?["image_url"] as? [String: Any])?["url"] as? String
        guard let url, url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else {
            let said = (message?["content"] as? String) ?? ""
            throw ChatError.modelDeclined(String(localized: "\(modelID) made no picture. \(said)", bundle: .module, comment: "Chat error banner").trimmingCharacters(in: .whitespaces))
        }
        return try ImageHTTP.image(base64: String(url[url.index(after: comma)...]))
    }
}
