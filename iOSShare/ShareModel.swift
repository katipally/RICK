import AVFoundation
import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers

/// What the person is sharing, staged in the App Group inbox as it loads so it is ready the moment they tap Send.
@MainActor @Observable
final class ShareModel {
    struct Piece: Identifiable {
        enum Kind { case link, text, image, video, file }
        let id = UUID()
        let kind: Kind
        let title: String
        var thumbnail: UIImage?
    }

    private(set) var pieces: [Piece] = []
    private(set) var loading = true
    private(set) var failure: String?
    var note = ""
    var destination = ShareInbox.Destination.chat

    let macName = ShareInbox.macName
    @ObservationIgnored private var staged: (id: String, folder: URL)?
    @ObservationIgnored private var files: [ShareInbox.File] = []
    @ObservationIgnored private var shared: [String] = []

    /// The Mac gets a written brief, so files that stay on this iPhone only go to the chat.
    var canHandToMac: Bool { macName != nil && files.isEmpty }
    var canSend: Bool { !loading && !(files.isEmpty && shared.isEmpty) }

    func load(_ providers: [NSItemProvider]) async {
        defer { loading = false }
        do { staged = try ShareInbox.stage() } catch { failure = String(localized: "Rick cannot save this share. Open Rick once and try again."); return }
        var skipped = 0
        for provider in providers {
            if files.count >= ShareInbox.maxFiles { skipped += 1; continue }
            do { try await take(provider) } catch { skipped += 1 }
        }
        if skipped > 0 { failure = String(localized: "\(skipped) items could not be added.") }
    }

    private func take(_ provider: NSItemProvider) async throws {
        guard let folder = staged?.folder else { return }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let file = try await copy(provider, as: .image, kind: .image, into: folder)
            pieces.append(Piece(kind: .image, title: file.name, thumbnail: Self.thumbnail(file.url(in: folder))))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            let file = try await copy(provider, as: .movie, kind: .file, into: folder)
            pieces.append(Piece(kind: .video, title: file.name, thumbnail: await Self.poster(file.url(in: folder))))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let type = provider.registeredContentTypes.first { $0 != .fileURL && $0.conforms(to: .item) } ?? .data
            let file = try await copy(provider, as: type, kind: .file, into: folder)
            pieces.append(Piece(kind: .file, title: file.name))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let link = try await read(provider, URL.self).absoluteString
            shared.append(link)
            pieces.append(Piece(kind: .link, title: link))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let text = try await read(provider, String.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            shared.append(text)
            pieces.append(Piece(kind: .text, title: text))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            let file = try await copy(provider, as: .data, kind: .file, into: folder)
            pieces.append(Piece(kind: .file, title: file.name))
        } else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
    }

    private func copy(_ provider: NSItemProvider, as type: UTType, kind: ShareInbox.File.Kind, into folder: URL) async throws -> ShareInbox.File {
        let file: ShareInbox.File = try await withCheckedThrowingContinuation { continuation in
            // The system deletes its temporary file when this returns, so the copy happens inside it.
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                guard let url else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)); return }
                continuation.resume(with: Result { try ShareInbox.add(url, kind: kind, to: folder) })
            }
        }
        files.append(file)
        return file
    }

    private func read<T: _ObjectiveCBridgeable & Sendable>(_ provider: NSItemProvider, _ type: T.Type) async throws -> T where T._ObjectiveCType: NSItemProviderReading {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: type) { object, error in
                if let object { continuation.resume(returning: object) } else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
            }
        }
    }

    /// A small decoded copy, since an extension has little memory and a photo is many megabytes.
    private nonisolated static func thumbnail(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 480]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(UIImage.init(cgImage:))
    }

    /// The first frame, decoded at tile size, since a clip is far too large to read whole.
    private nonisolated static func poster(_ url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        return (try? await generator.image(at: .zero).image).map(UIImage.init(cgImage:))
    }

    func send() throws {
        guard let staged else { return }
        let entry = ShareInbox.Entry(id: staged.id, createdAt: .now, destination: canHandToMac ? destination : .chat,
                                     note: note.trimmingCharacters(in: .whitespacesAndNewlines), shared: shared.joined(separator: "\n\n"), files: files)
        try ShareInbox.commit(entry, in: staged.folder)
        self.staged = nil
    }

    /// Nothing is left behind when the person backs out.
    func discard() {
        if let staged { ShareInbox.discard(id: staged.id) }
        staged = nil
    }
}
