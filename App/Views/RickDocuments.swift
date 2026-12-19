import AppKit
import SwiftUI

/// The long texts Rick ships in its bundle. Each opens in its own resizable window so it is never squeezed into the notch.
enum RickDocument: String {
    case acknowledgements = "THIRD_PARTY_NOTICES"
    case privacy
    case license = "LICENSE"

    var title: String {
        switch self {
        case .acknowledgements: String(localized: "Acknowledgements")
        case .privacy: String(localized: "What leaves your Mac")
        case .license: String(localized: "License")
        }
    }

    /// The license is plain text with no extension; the others are Markdown.
    var fileName: String { self == .license ? rawValue : rawValue + ".md" }

    @MainActor func show() { RickWindows.shared.show(rawValue, title: title) { RickDocumentView(document: self) } }
}

/// One window per kind of content. Showing a kind that is already open puts the new content in that window, where it already is.
@MainActor
final class RickWindows: NSObject, NSWindowDelegate {
    static let shared = RickWindows()
    private var open: [String: NSWindow] = [:]
    /// The share of the visible screen a new window takes, clamped to the screen and to `RickSize.sheetMin`.
    private static let share = CGSize(width: 0.45, height: 0.75)

    func show<Content: View>(_ key: String, title: String, @ViewBuilder content: () -> Content) {
        let host = NSHostingController(rootView: content().buttonStyle(.rick()).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.rickSolid))
        host.sizingOptions = []
        if let window = open[key] {
            let frame = window.frame
            window.contentViewController = host
            window.setFrame(frame, display: true)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        let minimum = NSSize(width: RickSize.sheetMin, height: RickSize.sheetMin)
        window.contentMinSize = minimum
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? minimum
        window.setContentSize(NSSize(width: min(max(screen.width * Self.share.width, minimum.width), screen.width),
                                     height: min(max(screen.height * Self.share.height, minimum.height), screen.height)))
        window.center()
        window.setFrameAutosaveName("RickDocument.\(key)")
        window.delegate = self
        open[key] = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        open = open.filter { $0.value !== closing }
    }
}

/// A bundled Markdown file, split into blocks off the main thread and built only as they scroll into view, so a 300 KB file opens at once.
struct RickDocumentView: View {
    let document: RickDocument
    @State private var blocks: [DocumentBlock]?
    @State private var failure: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                if let blocks {
                    ForEach(blocks) { DocumentBlockView(block: $0) }
                } else if let failure {
                    StatusLabel(text: "\(failure)", tone: .error)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .foregroundStyle(Color.rickTextPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RickSpacing.lg)
        }
        .scrollBounceBehavior(.basedOnSize)
        .task { await load() }
    }

    private func load() async {
        guard let url = Bundle.main.url(forResource: document.fileName, withExtension: nil) else {
            failure = String(localized: "This copy of Rick is missing \(document.fileName). Download Rick again to restore it.")
            return
        }
        let plain = document == .license
        do {
            blocks = try await Task.detached(priority: .userInitiated) {
                let text = try String(contentsOf: url, encoding: .utf8)
                return plain ? DocumentBlock.parsePlain(text) : DocumentBlock.parse(text)
            }.value
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// One heading, paragraph, list item or table row, or one paragraph of a code block, so no single row holds a whole license.
struct DocumentBlock: Identifiable, Sendable {
    enum Kind: Sendable, Equatable { case heading(Int), prose, item(marker: String), code }
    let id: Int
    let kind: Kind
    let text: String

    /// O(n) in the length of the text.
    static func parse(_ markdown: String) -> [DocumentBlock] {
        var blocks: [DocumentBlock] = []
        var paragraph: [String] = []
        var code: [String] = []
        var inCode = false
        func add(_ kind: Kind, _ text: String) { blocks.append(DocumentBlock(id: blocks.count, kind: kind, text: text)) }
        func endParagraph() { if !paragraph.isEmpty { add(.prose, paragraph.joined(separator: " ")); paragraph = [] } }
        func endCode() { if !code.isEmpty { add(.code, code.joined(separator: "\n")); code = [] } }
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if inCode { endCode() } else { endParagraph() }
                inCode.toggle()
            } else if inCode {
                if line.isEmpty { endCode() } else { code.append(String(raw)) }
            } else if line.isEmpty {
                endParagraph()
            } else if let level = headingLevel(line) {
                endParagraph()
                add(.heading(level), String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("|") {
                endParagraph()
                let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { add(.item(marker: "•"), cells.joined(separator: " · ")) }
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                endParagraph()
                add(.item(marker: "•"), String(line.dropFirst(2)))
            } else if let number = ordinal(line) {
                endParagraph()
                add(.item(marker: number + "."), String(line.dropFirst(number.count + 2)))
            } else {
                paragraph.append(line)
            }
        }
        endParagraph(); endCode()
        return blocks
    }

    /// Plain text, one monospaced block per paragraph so its line breaks and indentation stay as written. O(n) in the length of the text.
    static func parsePlain(_ text: String) -> [DocumentBlock] {
        text.components(separatedBy: "\n\n").enumerated().compactMap { index, paragraph in
            let trimmed = paragraph.trimmingCharacters(in: .newlines)
            return trimmed.allSatisfy(\.isWhitespace) ? nil : DocumentBlock(id: index, kind: .code, text: trimmed)
        }
    }

    /// "12" for "12. Text".
    private static func ordinal(_ line: String) -> String? {
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        return !digits.isEmpty && line.dropFirst(digits.count).hasPrefix(". ") ? String(digits) : nil
    }

    private static func headingLevel(_ line: String) -> Int? {
        let level = line.prefix { $0 == "#" }.count
        return (1...6).contains(level) && line.dropFirst(level).first == " " ? level : nil
    }
}

private struct DocumentBlockView: View {
    let block: DocumentBlock

    var body: some View {
        switch block.kind {
        case .heading(let level):
            Text(inline).font(level <= 2 ? .rickTitle : .rickRowEmphasis)
                .padding(.top, level <= 2 ? RickSpacing.lg : RickSpacing.xs)
                .accessibilityAddTraits(.isHeader)
        case .prose:
            Text(inline).font(.rickBody)
        case .item(let marker):
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
                Text(verbatim: marker).monospacedDigit()
                Text(inline)
            }
            .font(.rickBody)
        case .code:
            Text(verbatim: block.text).font(.rickMono).foregroundStyle(Color.rickTextSecondary)
        }
    }

    private var inline: AttributedString {
        (try? AttributedString(markdown: block.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(block.text)
    }
}
