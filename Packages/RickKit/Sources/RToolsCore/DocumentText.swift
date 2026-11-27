import CoreGraphics
import Foundation
import PDFKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

extension ContentExtractor {
    /// The first `maxPages` pages, one section each, stopping once `limit` bytes of text are made or `shouldStop` says so, which marks the result truncated.
    static func pdf(_ url: URL, limit: Int, shouldStop: @Sendable () -> Bool = { false }) throws -> ExtractedText {
        guard let document = PDFDocument(url: url) else { throw Failure.failed("can't open PDF") }
        if document.isLocked { throw Failure.skipped("password-protected") }
        var text = "", locations: [ExtractedText.Location] = [], stopped = false
        for index in 0..<min(document.pageCount, maxPages) where text.utf8.count < limit {
            if shouldStop() { stopped = true; break }
            guard let page = document.page(at: index), let words = page.string?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty else { continue }
            if !text.isEmpty { text += "\n\n" }
            locations.append(.init(label: "p\(index + 1)", offset: text.utf8.count))
            text += words
        }
        let truncated = stopped || document.pageCount > maxPages || text.utf8.count > limit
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

    /// rtf, doc and odt through the Cocoa text system; it needs no web view, so a background thread is fine. doc and odt are read by AppKit only.
    static func rich(_ url: URL, type ext: String, limit: Int) throws -> ExtractedText {
        let type: NSAttributedString.DocumentType
        switch ext {
        #if canImport(AppKit)
        case "doc": type = .docFormat
        case "odt": type = .openDocument
        #else
        case "doc", "odt": throw Failure.skipped("can be read on your Mac but not on iPhone")
        #endif
        default: type = .rtf
        }
        guard let text = try? NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil).string else { throw Failure.failed("can't read this document") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ExtractedText(text: String(decoding: trimmed.utf8.prefix(limit), as: UTF8.self), truncated: trimmed.utf8.count > limit)
    }
}
