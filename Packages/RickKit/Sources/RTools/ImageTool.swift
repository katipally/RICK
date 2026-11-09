import CryptoKit
import Foundation
import FoundationModels
import RChat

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

    var fileExtension: String {
        switch mediaType {
        case "image/jpeg": "jpg"
        case "image/webp": "webp"
        default: "png"
        }
    }
}

/// Something that turns a description into a picture: a cloud provider with the user's key, or Apple's on-device model.
public protocol ImageGenerating: Sendable {
    func generate(prompt: String, aspect: ImageAspect) async throws -> GeneratedImage
}

@Generable public struct GenerateImageArguments: Sendable {
    @Guide(description: "What the picture shows, in detail: subject, style, setting, mood, and any words that must appear in it") public var prompt: String
    @Guide(description: "Shape of the picture. Default square.") public var aspect: ImageAspect?
}

public struct GenerateImageTool: Tool {
    public let name = "generate_image"
    public let description = "Create a picture from a description and save it as a file. Use only when the user asks for an image. Sends the description to the user's chosen image model."
    let gate: ToolGate
    let generator: any ImageGenerating
    let directory: URL

    public func call(arguments a: GenerateImageArguments) async throws -> String {
        try await gate.run(name, "create", Page.clip(a.prompt, 60), ask: { gate.readOnly ? Ask("Create a picture", .reversibleWrite) : nil }) {
            guard let prompt = a.prompt.nonEmpty else { throw ChatError.invalidRequest("Provide prompt.") }
            let image = try await generator.generate(prompt: prompt, aspect: a.aspect ?? .square)
            let file = try save(image)
            gate.trace.report(child: .image(source: ImageSource(mediaType: image.mediaType, file: file.lastPathComponent, name: Page.clip(prompt, 120))))
            return "Saved the picture to \"\(file.path)\" (\(image.mediaType), \(image.data.count / 1_024) KB). The chat already shows it; do not paste image data or repeat the path. To show it in a card use image mode gallery with url attachment:\(file.lastPathComponent)."
        }
    }

    /// Named by the SHA-256 of its bytes with the attachment store's scheme, so the same file resolves there and one picture is stored once.
    private func save(_ image: GeneratedImage) throws -> URL {
        let name = SHA256.hash(data: image.data).map { String(format: "%02x", $0) }.joined() + "." + image.fileExtension
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try image.data.write(to: url, options: .atomic)
        }
        return url
    }
}

extension RickTools {
    /// `generate_image`, built for one turn, or nothing when no image model is configured. Kept out of `make` like `cards`, so it is only offered when image output is on.
    /// `directory` is the attachments folder, where the file lands under the name the attachment store would give it.
    public static func images(generator: (any ImageGenerating)?, directory: URL, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        guard let generator else { return [] }
        return [GenerateImageTool(gate: ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, taskID: taskID, caller: caller), generator: generator, directory: directory)]
    }
}
