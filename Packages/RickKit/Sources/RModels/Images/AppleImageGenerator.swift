import CoreGraphics
import Foundation
import ImageIO
import ImagePlayground
import RChat
import RTools
import UniformTypeIdentifiers

/// Image Playground's on-device model through `ImageCreator`. Nothing leaves this Mac, so there is no key or consent.
/// `ImageCreator` is deprecated in macOS 27 in favour of the Image Playground sheet, which needs a window; a turn has none, so this stays until it is removed.
struct AppleImageGenerator: ImageGenerating {
    /// An `ImagePlaygroundStyle` id such as "illustration".
    var style: String

    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage {
        do {
            let creator = try await ImageCreator()
            guard let chosen = creator.availableStyles.first(where: { $0.id == style }) ?? creator.availableStyles.first else {
                throw ChatError.unavailable(String(localized: "Image Playground offers no styles on this Mac right now.", bundle: .module, comment: "Chat error banner"))
            }
            var options = ImagePlaygroundOptions()
            options.sizeSpecification = .closest(to: Self.size(aspect))
            for try await created in creator.images(for: [.text(prompt)], style: chosen, options: options, limit: 1) {
                guard let data = Self.png(created.cgImage) else { break }
                return GeneratedImage(data: data, mediaType: "image/png")
            }
            throw ChatError.unavailable(String(localized: "Image Playground made no picture. Try a different description.", bundle: .module, comment: "Chat error banner"))
        } catch let error as ImageCreator.Error {
            throw Self.chatError(error)
        }
    }

    static func chatError(_ error: ImageCreator.Error) -> ChatError {
        switch error {
        case .notSupported: .unavailable("This Mac cannot run Image Playground. Choose another image model in Settings.")
        case .unavailable: .unavailable("Image Playground is not ready. Turn on Apple Intelligence in System Settings, and wait for its models to finish downloading.")
        case .unsupportedLanguage: .invalidRequest("Image Playground does not support the language of this description. Describe the picture in English.")
        case .conceptsRequirePersonIdentity, .faceInImageTooSmall, .unsupportedInputImage: .invalidRequest("Image Playground could not use that description. Describe the picture in words only.")
        case .backgroundCreationForbidden: .unavailable("Image Playground only makes pictures while Rick is in front. Bring Rick forward and try again.")
        case .creationCancelled, .creationFailed: .unavailable("Image Playground could not make that picture. Try a different description.")
        @unknown default: .unavailable("Image Playground could not make that picture.")
        }
    }

    /// The names Image Playground offers on this Mac, or nil when it is unavailable.
    static func styles() async -> [String]? { try? await ImageCreator().availableStyles.map(\.id) }

    private static func size(_ aspect: ImageAspect) -> CGSize {
        switch aspect {
        case .square: CGSize(width: 1024, height: 1024)
        case .landscape: CGSize(width: 1536, height: 1024)
        case .portrait: CGSize(width: 1024, height: 1536)
        }
    }

    private static func png(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? output as Data : nil
    }
}
