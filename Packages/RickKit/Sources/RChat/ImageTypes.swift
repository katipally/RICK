import Foundation
import FoundationModels

@Generable public enum ImageAspect: String, Sendable, CaseIterable {
    case square, landscape, portrait

    /// Ratios every backend accepts: OpenAI maps them to its three sizes, Gemini and OpenRouter take them as written.
    public var ratio: String {
        switch self {
        case .square: "1:1"
        case .landscape: "3:2"
        case .portrait: "2:3"
        }
    }
}

public struct GeneratedImage: Sendable, Equatable {
    public var data: Data
    public var mediaType: String
    public init(data: Data, mediaType: String) { self.data = data; self.mediaType = mediaType }
}

/// Something that turns a description into a picture: a cloud provider with the user's key, or Apple's on-device model.
public protocol ImageGenerating: Sendable {
    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage
}
