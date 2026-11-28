import PhotosUI
import RDesign
import SwiftChat
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A photo or file the person added to the message being written, already copied into the app's temporary folder so it outlives the picker.
struct ComposerAttachment: Identifiable, Equatable {
    enum Kind { case image, file }

    let id: UUID
    let kind: Kind
    let name: String
    let bytes: Int64?
    /// Where it was staged, under `ComposerStaging.root`.
    let url: URL

    /// What `ThreadModel.send` takes, which stores it and reads it for the model.
    var media: MessageMedia {
        switch kind {
        case .image: .image(url: url)
        case .file: .file(url: url, name: name, size: bytes)
        }
    }

    /// The path under `ComposerStaging.root`, which `Thumbnails` reads a picture from.
    var stagedPath: String { id.uuidString + "/" + url.lastPathComponent }
}

/// Copies picked files under one folder per attachment, so two files with the same name never collide. Everything here is synchronous file work: call it off the main actor.
enum ComposerStaging {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("Composer", isDirectory: true)

    /// A security-scoped URL is opened for the copy and closed after it. `kind` is read from the file's type when not given.
    static func copy(_ source: URL, kind: ComposerAttachment.Kind? = nil, scoped: Bool = false) throws -> ComposerAttachment {
        let opened = scoped && source.startAccessingSecurityScopedResource()
        defer { if opened { source.stopAccessingSecurityScopedResource() } }
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: target)
        return try attachment(id: id, at: target, kind: kind)
    }

    static func write(jpeg: Data, named name: String) throws -> ComposerAttachment {
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        try jpeg.write(to: target)
        return try attachment(id: id, at: target, kind: .image)
    }

    /// A file made from words, for a message put back in the composer whose file reached it only as text.
    static func write(text: String, named name: String) throws -> ComposerAttachment {
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: target)
        return try attachment(id: id, at: target, kind: .file)
    }

    private static func attachment(id: UUID, at target: URL, kind: ComposerAttachment.Kind?) throws -> ComposerAttachment {
        let values = try target.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        let isImage = kind.map { $0 == .image } ?? (values.contentType?.conforms(to: .image) ?? false)
        return ComposerAttachment(id: id, kind: isImage ? .image : .file, name: target.lastPathComponent, bytes: values.fileSize.map(Int64.init), url: target)
    }

    static func discard(_ attachment: ComposerAttachment) {
        try? FileManager.default.removeItem(at: attachment.url.deletingLastPathComponent())
    }
}

/// What the Photos picker hands over: the picture as a file, copied straight from the library without loading it into memory.
struct PickedPhoto: Transferable {
    let attachment: ComposerAttachment

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            PickedPhoto(attachment: try ComposerStaging.copy(received.file, kind: .image))
        }
    }
}

/// What the system Paste button hands over: a picture as its bytes, or text. Nothing is read from the clipboard until the person taps the button.
struct PastedClip: Transferable {
    enum Content: Sendable { case image(Data), text(String) }
    let content: Content

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { PastedClip(content: .image($0)) }
        DataRepresentation(importedContentType: .plainText) { PastedClip(content: .text(String(decoding: $0, as: UTF8.self))) }
    }
}

// MARK: chips

/// The attachments above the text, side by side and scrolling sideways. A photo is a square thumbnail and a file a name with its size; each has a remove badge on its corner.
struct AttachmentChips: View {
    let attachments: [ComposerAttachment]
    let importing: Int
    let remove: (ComposerAttachment) -> Void
    @ScaledMetric(relativeTo: .body) private var tile = RickSize.hitTarget + RickSpacing.xl

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: RickSpacing.sm) {
                ForEach(attachments) { attachment in
                    Chip(attachment: attachment, tile: tile) { remove(attachment) }
                }
                if importing > 0 {
                    ProgressView()
                        .frame(width: tile, height: tile)
                        .background(Color.rickSurfaceActive, in: RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
                        .accessibilityLabel(Text("Adding"))
                }
            }
            .padding(.top, RickSize.hitTarget / 2)
            .padding(.horizontal, RickSize.hitTarget / 2)
        }
        .scrollIndicators(.hidden)
        .padding(.top, -RickSize.hitTarget / 2)
        .padding(.horizontal, -RickSize.hitTarget / 2)
    }

    private struct Chip: View {
        let attachment: ComposerAttachment
        let tile: CGFloat
        let remove: () -> Void
        @Environment(\.displayScale) private var scale
        @State private var image: UIImage?

        private static let size = ByteCountFormatStyle(style: .file)

        var body: some View {
            Group {
                switch attachment.kind {
                case .image: photo
                case .file: file
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
            .overlay(alignment: .topTrailing) { removeBadge }
        }

        private var photo: some View {
            Color.rickSurfaceActive
                .frame(width: tile, height: tile)
                .overlay {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo").font(.rickTabGlyph).foregroundStyle(Color.rickTextTertiary)
                    }
                }
                .clipped()
                .task(id: attachment.id) {
                    let pixels = Thumbnails.pixels(points: tile, scale: scale)
                    image = await Thumbnails.shared.image(file: attachment.stagedPath, pixels: pixels, directory: ComposerStaging.root, fetcher: nil)
                }
                .accessibilityLabel(Text(verbatim: attachment.name))
        }

        private var file: some View {
            HStack(spacing: RickSpacing.sm) {
                Image(systemName: "doc").font(.rickTabGlyph).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(verbatim: attachment.name).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                    if let bytes = attachment.bytes { Text(bytes.formatted(Self.size)).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
                }
            }
            .padding(.horizontal, RickSpacing.md)
            .frame(minHeight: tile)
            .frame(maxWidth: RickSize.sheetMin)
            .background(Color.rickSurfaceActive)
            .accessibilityElement(children: .combine)
        }

        /// Centered on the chip's corner, in a full touch target, so the corner of a small chip is still easy to hit.
        private var removeBadge: some View {
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.rickGlyph)
                    .foregroundStyle(Color.rickTextPrimary)
                    .frame(width: RickSize.iconAction, height: RickSize.iconAction)
                    .background(Color.rickSolidRaised, in: Circle())
                    .overlay(Circle().stroke(Color.rickStroke, lineWidth: RickSize.hairline))
                    .frame(width: RickSize.hitTarget, height: RickSize.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .offset(x: RickSize.hitTarget / 2, y: -RickSize.hitTarget / 2)
            .accessibilityLabel(Text("Remove \(attachment.name)"))
        }
    }
}

// MARK: camera

/// The system camera for one photo. It hands back the picture, or nil when the person cancels.
struct CameraCapture: UIViewControllerRepresentable {
    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    let finish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (UIImage?) -> Void

        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
    }
}
