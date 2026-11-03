import AppKit
import Darwin
import Foundation
import PDFKit
import Synchronization

/// What `rick extract FILE` does inside the child process: reads the file the way `ContentExtractor` does, with placeholders never downloaded,
/// and prints one JSON `Reply`. A watchdog ends the process if it grows by a gigabyte.
public enum ExtractHelper {
    struct Reply: Codable {
        var text: ExtractedText?
        var error: String?
        var skipped: Bool?
    }

    /// The JSON to print and whether the file was read.
    public static func run(path: String, limit: Int) -> (json: String, succeeded: Bool) {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let watchdog = ExtractWatchdog()
        watchdog.start()
        defer { watchdog.stop() }
        let reply: Reply
        do { reply = Reply(text: try ContentExtractor.extractInProcess(URL(fileURLWithPath: path), limit: limit)) } catch let failure as ContentExtractor.Failure {
            switch failure {
            case .skipped(let why): reply = Reply(error: why, skipped: true)
            case .failed(let why), .unavailable(let why): reply = Reply(error: why)
            }
        } catch { reply = Reply(error: error.localizedDescription) }
        return (String(decoding: (try? JSONEncoder().encode(reply)) ?? Data(), as: UTF8.self) + "\n", reply.text != nil)
    }
}

/// Ends the process when it has grown past `limit` since it started. Apple's PDF text extraction has grown without end on some files, and nothing from inside can stop it.
/// Exit 75 (EX_TEMPFAIL) tells the parent that the file, not the helper, was the trouble.
final class ExtractWatchdog: Sendable {
    static let exitCode: Int32 = 75
    static let growthLimit: UInt64 = 1 << 30

    private let limit: UInt64, interval: TimeInterval, onExceed: @Sendable () -> Void
    private let stopped = Mutex(false)

    init(limit: UInt64 = growthLimit, interval: TimeInterval = 0.2, onExceed: @escaping @Sendable () -> Void = { _exit(ExtractWatchdog.exitCode) }) {
        self.limit = limit; self.interval = interval; self.onExceed = onExceed
    }

    func start() {
        let baseline = Self.footprint() ?? 0
        Thread.detachNewThread { [self] in
            while !stopped.withLock({ $0 }) {
                Thread.sleep(forTimeInterval: interval)
                if let now = Self.footprint(), now > baseline, now - baseline > limit {
                    onExceed()
                    return
                }
            }
        }
    }

    func stop() { stopped.withLock { $0 = true } }

    /// The memory Activity Monitor counts for this process.
    static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}

extension ContentExtractor {
    /// The first `maxPages` pages, one section each, stopping once `limit` bytes of text are made.
    static func pdf(_ url: URL, limit: Int) throws -> ExtractedText {
        guard let document = PDFDocument(url: url) else { throw Failure.failed("can't open PDF") }
        if document.isLocked { throw Failure.skipped("password-protected") }
        var text = "", locations: [ExtractedText.Location] = []
        for index in 0..<min(document.pageCount, maxPages) where text.utf8.count < limit {
            guard let page = document.page(at: index), let words = page.string?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty else { continue }
            if !text.isEmpty { text += "\n\n" }
            locations.append(.init(label: "p\(index + 1)", offset: text.utf8.count))
            text += words
        }
        let truncated = document.pageCount > maxPages || text.utf8.count > limit
        return ExtractedText(text: String(decoding: text.utf8.prefix(limit), as: UTF8.self), title: pdfTitle(url), locations: locations.filter { $0.offset < limit }, truncated: truncated)
    }

    /// Only the `/Title` entry, through CoreGraphics: PDFKit's own attribute dictionary raises an uncaught exception for some files.
    private static func pdfTitle(_ url: URL) -> String? {
        guard let document = CGPDFDocument(url as CFURL), let info = document.info else { return nil }
        var title: CGPDFStringRef?
        guard CGPDFDictionaryGetString(info, "Title", &title), let title, let text = CGPDFStringCopyTextString(title) else { return nil }
        let name = (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// rtf, doc and odt through the Cocoa text system; it needs no web view, so a background thread is fine.
    static func rich(_ url: URL, type ext: String, limit: Int) throws -> ExtractedText {
        let type: NSAttributedString.DocumentType = switch ext {
        case "doc": .docFormat
        case "odt": .openDocument
        default: .rtf
        }
        guard let text = try? NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil).string else { throw Failure.failed("can't read this document") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ExtractedText(text: String(decoding: trimmed.utf8.prefix(limit), as: UTF8.self), truncated: trimmed.utf8.count > limit)
    }
}
