import Foundation
import RHome

/// Keeps the whole of a tool result that was too large for the model's window, so the model reads the rest in pages instead of running the tool again.
/// A file is named by a digest of the redacted text, so the same output has the same path and the same line every time, which keeps a replayed history byte for byte.
/// Files older than `maxAge` are removed on the next save. O(files in the folder + size of the text) per save.
public struct ResultSpill: Sendable {
    public static let maxAge: TimeInterval = 24 * 60 * 60
    /// Bounds the work of redacting and writing an enormous result.
    static let maxCharacters = 2_000_000
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// The line that tells the model where the whole text is, or nil when it could not be saved. Lines that look like a credential are saved as `[redacted]`, as in the step record.
    public func save(_ text: String, now: Date = .now) -> String? {
        let kept = Redaction.redact(String(text.prefix(Self.maxCharacters)))
        let file = folder.appendingPathComponent(String(Redaction.digest(kept).prefix(24)) + ".txt")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            sweep(before: now.addingTimeInterval(-Self.maxAge))
            try Data(kept.utf8).write(to: file, options: .atomic)
        } catch {
            RickLog.error("A large tool result could not be saved, so it is cut instead: \(error.localizedDescription)")
            return nil
        }
        return "Full output saved at \(file.path); read it with files read using offset."
    }

    private func sweep(before cutoff: Date) {
        let key = URLResourceKey.contentModificationDateKey
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [key])) ?? [] {
            if let changed = try? file.resourceValues(forKeys: [key]).contentModificationDate, changed < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }
}
