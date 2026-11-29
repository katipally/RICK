import AppIntents
import CoreImage
import CoreVideo
import Foundation
import RPhone
#if canImport(VisualIntelligence)
import VisualIntelligence
#endif

/// Rick as a result in iPhone's visual search ("Ask Rick about this"). Off until the person turns Visual Intelligence on in What Rick can see. The capture waits in the caches folder
/// until the person picks the result, and nothing reaches a chat or a model before that.
enum VisualCapture {
    static let longest = 1_600.0
    private static let keep = 3
    private static let lifetime: TimeInterval = 3_600

    private static var folder: URL {
        URL.cachesDirectory.appendingPathComponent("VisualCapture", isDirectory: true)
    }

    private static func directory(of id: String) -> URL { folder.appendingPathComponent(id, isDirectory: true) }

    static func url(of id: String) -> URL { directory(of: id).appendingPathComponent("Photo.jpg") }

    /// What iOS called the scene, kept beside the picture because the system hands the app only the id back.
    static func labels(of id: String) -> String { (try? String(contentsOf: directory(of: id).appendingPathComponent("labels.txt"), encoding: .utf8)) ?? "" }

    /// The picture as a JPEG no longer than `longest` points a side, so a full camera frame is not carried around. O(pixels).
    static func save(_ pixels: CVReadOnlyPixelBuffer, labels: String) throws -> String {
        var image = pixels.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }
        let scale = longest / max(image.extent.width, image.extent.height)
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        guard let jpeg = try CIContext().jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? image.colorSpace ?? CGColorSpaceCreateDeviceRGB()) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        prune()
        let id = UUID().uuidString
        try FileManager.default.createDirectory(at: directory(of: id), withIntermediateDirectories: true)
        try jpeg.write(to: url(of: id), options: .atomic)
        try Data(labels.utf8).write(to: directory(of: id).appendingPathComponent("labels.txt"), options: .atomic)
        return id
    }

    static func exists(_ id: String) -> Bool { FileManager.default.fileExists(atPath: url(of: id).path) }

    static func discard(_ id: String) { try? FileManager.default.removeItem(at: directory(of: id)) }

    /// Captures nobody picked go after an hour, and only the newest few stay. O(files).
    private static func prune() {
        let keys: [URLResourceKey] = [.creationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? [])
            .map { ($0, (try? $0.resourceValues(forKeys: Set(keys)))?.creationDate ?? .distantPast) }.sorted { $0.1 > $1.1 }
        for (index, file) in files.enumerated() where index >= keep - 1 || Date.now.timeIntervalSince(file.1) > lifetime { try? FileManager.default.removeItem(at: file.0) }
    }
}

struct SeenThingEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Something to ask Rick about")
    static var defaultQuery: SeenThingQuery { SeenThingQuery() }

    var id: String
    var summary: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Ask Rick about this", subtitle: summary.isEmpty ? nil : LocalizedStringResource(stringLiteral: summary), image: .init(systemName: "sparkles"))
    }
}

struct SeenThingQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [SeenThingEntity] {
        identifiers.filter(VisualCapture.exists).map { SeenThingEntity(id: $0, summary: VisualCapture.labels(of: $0)) }
    }
}

// The simulator SDK ships no VisualIntelligence module, so visual search exists only in device builds.
#if canImport(VisualIntelligence)
/// The one query iOS asks for visual search. It answers with a single "Ask Rick" result when the switch is on, and nothing otherwise.
struct RickVisualQuery: IntentValueQuery {
    static let labelCount = 3

    func values(for input: SemanticContentDescriptor) async throws -> [SeenThingEntity] {
        guard ContextConsent.shared.isOn(.visualIntelligence), let pixels = input.pixelBuffer else { return [] }
        let summary = input.labels.prefix(Self.labelCount).joined(separator: ", ")
        return [SeenThingEntity(id: try VisualCapture.save(pixels, labels: summary), summary: summary)]
    }
}
#endif

/// Picking the result hands the picture to the same inbox the share sheet uses, so the app sends it to the main chat when it comes to the front.
struct AskRickAboutThisIntent: OpenIntent {
    static let title: LocalizedStringResource = "Ask Rick about This"
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Item") var target: SeenThingEntity

    @MainActor func perform() async throws -> some IntentResult {
        defer { VisualCapture.discard(target.id) }
        guard ContextConsent.shared.isOn(.visualIntelligence), VisualCapture.exists(target.id) else { throw RickIntentError.failed(String(localized: "That picture is no longer there.")) }
        let staged = try ShareInbox.stage()
        let file = try ShareInbox.add(VisualCapture.url(of: target.id), kind: .image, to: staged.folder)
        let seen = VisualCapture.labels(of: target.id)
        let labels = seen.isEmpty ? "" : "\n\n" + String(localized: "iOS saw: \(seen)")
        try ShareInbox.commit(ShareInbox.Entry(id: staged.id, createdAt: .now, destination: .chat, note: String(localized: "What am I looking at?") + labels, shared: "", files: [file]), in: staged.folder)
        RickRuntime.shared.open(.open)
        return .result()
    }
}
