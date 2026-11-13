import AppKit
import ImageIO
import RChat
import RTools
import SwiftUI
import UniformTypeIdentifiers

/// Loads dropped/opened files into chat attachments. Images become vision input;
/// documents and text files become inline context.
enum AttachmentLoader {
    static let maxImageDimension: CGFloat = 1568 // Bound local image token use and latency
    static let maxImageBytes = 20_000_000
    /// How long a file still in iCloud is waited for after the user attached it.
    static let downloadWait = Duration.seconds(20)

    /// An image, or the text of a document or text file cut to `characters` with a marker saying so. Nil is a file the loader cannot read: the caller keeps its path instead.
    /// `materialize` makes a placeholder local first; `extract` reads the words, which for a PDF means the helper process.
    static func load(url: URL, characters: Int = MentionCategories.characters(contextTokens: nil),
                     materialize: (URL) async -> Bool = { await materialized($0) },
                     extract: (URL, Int) async throws -> ExtractedText = { try await ContentExtractor.extract($0, limit: $1) }) async -> Attachment? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { return nil }
        let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
        if isImage, (values.fileSize ?? Int.max) > maxImageBytes { return nil }
        guard ContentExtractor.skipReason(forName: url.lastPathComponent) == nil, await materialize(url) else { return nil }
        if isImage { return loadImage(url: url) }
        // A character is at most 4 UTF-8 bytes, so this reads enough for `characters` without reading a whole large file.
        let limit = characters * 4
        let extracted: ExtractedText?
        if ContentExtractor.kind(of: url.lastPathComponent) == nil { extracted = plainText(url, limit: limit) } else { extracted = try? await extract(url, limit) }
        guard let extracted, !extracted.text.isEmpty else { return nil }
        return Attachment(filename: url.lastPathComponent, text: fit(extracted, characters: characters))
    }

    /// `load(url:)` off the main thread, which a large image or file would otherwise block.
    static func loadOffMain(url: URL, characters: Int = MentionCategories.characters(contextTokens: nil)) async -> Attachment? {
        await Task.detached { await load(url: url, characters: characters) }.value
    }

    /// `[truncated: first N of M characters]` when the text was cut, with M only when the whole file was read.
    static func fit(_ extracted: ExtractedText, characters: Int) -> String {
        let total = extracted.text.count
        guard extracted.truncated || total > characters else { return extracted.text }
        let kept = min(characters, total)
        return String(extracted.text.prefix(kept)) + "\n\n[truncated: first \(kept)" + (extracted.truncated ? "" : " of \(total)") + " characters]"
    }

    /// A file with no known extension is read as UTF-8 text if it is text at all.
    private static func plainText(_ url: URL, limit: Int) -> ExtractedText? {
        guard let handle = try? FileHandle(forReadingFrom: url), let read = try? handle.read(upToCount: limit + 1) else { return nil }
        try? handle.close()
        var data = read.prefix(limit)
        // A read cut inside a character leaves up to 3 stray bytes at the end.
        for _ in 0..<4 {
            if let text = String(data: data, encoding: .utf8), !text.contains("\0") {
                return ContentExtractor.containsSecret(text) ? nil : ExtractedText(text: text, truncated: read.count > limit)
            }
            data = data.dropLast()
        }
        return nil
    }

    /// True for an iCloud or File Provider placeholder, whose bytes are not on this Mac yet.
    static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// What to tell the user when `url` could not become an attachment because it is still in iCloud and its path was kept instead; nil for any other file.
    static func cloudNotice(for url: URL) -> String? {
        isDataless(url) ? String(localized: "\(url.lastPathComponent) is still in iCloud. Rick got its path instead.") : nil
    }

    /// Makes a placeholder local and waits for it up to `timeout`, since the user asked for this file. Background indexing never does this; it leaves placeholders alone.
    /// `download` returns what stops the download, called when the wait ends with the file still not here.
    static func materialized(_ url: URL, timeout: Duration = downloadWait, dataless: (URL) -> Bool = isDataless, download: (URL) -> () -> Void = startDownload) async -> Bool {
        guard dataless(url) else { return true }
        let stop = download(url)
        let deadline = ContinuousClock.now + timeout
        while dataless(url), ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(200))) != nil {}
        let arrived = !dataless(url)
        if !arrived { stop() }
        return arrived
    }

    /// iCloud Drive items start downloading through the ubiquity API. Any other File Provider downloads when a coordinated read of the item is granted;
    /// the asynchronous form holds no thread while it waits, and `cancel` ends the wait.
    private static func startDownload(_ url: URL) -> () -> Void {
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            return {}
        } catch {
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(with: [.readingIntent(with: url, options: .withoutChanges)], queue: OperationQueue()) { _ in }
            return { coordinator.cancel() }
        }
    }

    /// Decodes at reduced size, so a large photo is never held in memory at full resolution.
    static func loadImage(url: URL) -> Attachment? {
        thumbnailAttachment(CGImageSourceCreateWithURL(url as CFURL, nil), filename: url.lastPathComponent)
    }

    /// Decodes dropped image bytes at reduced size, like a file.
    static func loadImage(data: Data, filename: String) -> Attachment? {
        thumbnailAttachment(CGImageSourceCreateWithData(data as CFData, nil), filename: filename)
    }

    private static func thumbnailAttachment(_ source: CGImageSource?, filename: String) -> Attachment? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxImageDimension,
                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        guard let source,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let encoded = encodeImage(image) else { return nil }
        return Attachment(filename: filename, image: encoded)
    }

    static func loadImage(_ image: NSImage, filename: String) -> Attachment? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let source = encodeImage(cgImage) else { return nil }
        return Attachment(filename: filename, image: source)
    }

    private static func encodeImage(_ image: CGImage) -> ImageSource? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7,
                                                       kCGImageDestinationImageMaxPixelSize: maxImageDimension] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return ImageSource(mediaType: "image/jpeg", base64Data: (data as Data).base64EncodedString())
    }
}

/// What a drop on the notch or the panel carries, and which of it becomes an attachment. A file wins over an image and an image over text, because a drag from Finder
/// or a browser offers several forms of the same thing and the richest is the one declared first.
enum DropIntake {
    enum Item: Equatable, Transferable {
        case file(URL), image(Data), text(String)

        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation(importedContentType: .fileURL) { data in
                guard let url = URL(dataRepresentation: data, relativeTo: nil) else { throw CocoaError(.fileReadCorruptFile) }
                return Item.file(url)
            }
            DataRepresentation(importedContentType: .image) { Item.image($0) }
            DataRepresentation(importedContentType: .plainText) { Item.text(String(decoding: $0, as: UTF8.self)) }
        }
    }

    /// Each attachment is read into the model's context, so a draft stops here however many files are dropped.
    static let maxAttachments = 10
    /// Past this a document is not worth reading even in part: extraction would still have to open it.
    static let maxFileBytes = 200_000_000

    /// What a file on disk is, or nil when it cannot be inspected.
    struct FileInfo { var isFolder: Bool; var bytes: Int }

    /// Splits `items` into what to load, in order, and one sentence per refusal for the person. `room` is how many more attachments the draft takes. O(items).
    static func screen(_ items: [Item], room: Int, inspect: (URL) -> FileInfo? = fileInfo) -> (accepted: [Item], notes: [String]) {
        var accepted: [Item] = [], notes: [String] = [], skipped = 0
        for item in items {
            if let note = refusal(of: item, inspect: inspect) {
                notes.append(note)
            } else if item == .text("") {
                continue
            } else if accepted.count >= max(0, room) {
                skipped += 1
            } else {
                accepted.append(item)
            }
        }
        if skipped > 0 { notes.append(String(localized: "A message holds \(maxAttachments) attachments at most, so \(skipped) more were left out.")) }
        return (accepted, notes)
    }

    private static func refusal(of item: Item, inspect: (URL) -> FileInfo?) -> String? {
        switch item {
        case .file(let url):
            guard url.isFileURL else { return String(localized: "\(url.absoluteString) is a web link, not a file.") }
            guard let info = inspect(url) else { return String(localized: "Couldn’t read \(url.lastPathComponent).") }
            if info.isFolder { return String(localized: "\(url.lastPathComponent) is a folder. Attach the files in it, or tell Rick the folder’s name.") }
            if info.bytes > maxFileBytes { return String(localized: "\(url.lastPathComponent) is too large to read.") }
            let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
            if isImage, info.bytes > AttachmentLoader.maxImageBytes { return String(localized: "\(url.lastPathComponent) is over \(AttachmentLoader.maxImageBytes / 1_000_000) MB, the most an image can be.") }
            return nil
        case .image(let data):
            return data.count > AttachmentLoader.maxImageBytes ? String(localized: "That image is over \(AttachmentLoader.maxImageBytes / 1_000_000) MB, the most an image can be.") : nil
        case .text(let text): return text.utf8.count > maxFileBytes ? String(localized: "That text is too large to read.") : nil
        }
    }

    static func fileInfo(_ url: URL) -> FileInfo? {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return nil }
        return FileInfo(isFolder: values.isDirectory == true, bytes: values.fileSize ?? 0)
    }

    /// An attachment for one screened item; nil when it cannot be read as one. Dropped text and images carry no name, so they get a plain one.
    static func load(_ item: Item, characters: Int) async -> Attachment? {
        switch item {
        case .file(let url):
            return await AttachmentLoader.loadOffMain(url: url, characters: characters)
        case .image(let data):
            return await Task.detached { AttachmentLoader.loadImage(data: data, filename: String(localized: "Dropped image")) }.value
        case .text(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Attachment(filename: String(localized: "Dropped text"), text: AttachmentLoader.fit(ExtractedText(text: trimmed, truncated: false), characters: characters))
        }
    }
}
