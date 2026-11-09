import ApplicationServices
import Foundation

/// A stretch of text in one font, as `AXAttributedStringForRange` reports it.
struct FontRun: Sendable, Equatable {
    var font: String
    var size: Double
    var length: Int

    /// The font's own name carries its weight and slant, which is all Accessibility says about them.
    var bold: Bool { Self.names(font, ["bold", "black", "heavy"]) }
    var italic: Bool { Self.names(font, ["italic", "oblique"]) }

    private static func names(_ font: String, _ words: [String]) -> Bool {
        let lowered = font.lowercased()
        return words.contains { lowered.contains($0) }
    }
}

/// What a text area says about the font of its selection, or of its text when nothing is selected. It lets a formatting claim be checked
/// from attributes instead of from how the text looks.
struct TextStyle: Sendable, Equatable {
    /// Most characters read for the fonts, so a very long document costs one bounded call.
    static let readLimit = 4000
    /// Most runs summed, and most fonts named.
    static let runLimit = 64
    static let fontsListed = 3

    var selection: NSRange
    var characters: Int
    var runs: [FontRun]

    var isSelection: Bool { selection.length > 0 }
    /// Nil when the runs differ.
    var bold: Bool? { unanimous(\.bold) }
    var italic: Bool? { unanimous(\.italic) }

    private func unanimous(_ trait: KeyPath<FontRun, Bool>) -> Bool? {
        guard let first = runs.first?[keyPath: trait] else { return nil }
        return runs.allSatisfy { $0[keyPath: trait] == first } ? first : nil
    }

    /// `selection chars 0-14: bold, Helvetica-Bold 12pt`, or `text 14 chars, caret 14: regular, Helvetica 12pt`.
    var summary: String {
        let where_ = isSelection ? "selection chars \(selection.location)-\(NSMaxRange(selection))" : "text \(characters) chars, caret \(selection.location)"
        let look: String
        switch (bold, italic) {
        case (true?, true?): look = "bold italic"
        case (true?, false?): look = "bold"
        case (false?, true?): look = "italic"
        case (false?, false?): look = "regular"
        default: look = "mixed"
        }
        var fonts: [String] = []
        for run in runs {
            let name = "\(run.font) \(run.size.rounded() == run.size ? String(Int(run.size)) : String(run.size))pt"
            if !fonts.contains(name) { fonts.append(name) }
        }
        return "\(where_): \(look), \(fonts.prefix(Self.fontsListed).joined(separator: " | "))\(fonts.count > Self.fontsListed ? " | ..." : "")"
    }
}

extension ComputerElement {
    /// The style of the selection, or of the first `readLimit` characters when nothing is selected. Nil for an empty field or one that reports no fonts.
    func textStyle() -> TextStyle? {
        guard let selection = textSelection(), let count = text("AXNumberOfCharacters").flatMap(Int.init) ?? text(kAXValueAttribute)?.utf16.count, count > 0 else { return nil }
        let held = NSRange(location: 0, length: count)
        let chosen = NSIntersectionRange(selection, held)
        let range = chosen.length > 0 ? chosen : NSRange(location: 0, length: min(count, TextStyle.readLimit))
        let read = NSRange(location: range.location, length: min(range.length, TextStyle.readLimit))
        guard let runs = fontRuns(in: read), !runs.isEmpty else { return nil }
        return TextStyle(selection: chosen.length > 0 ? chosen : NSRange(location: min(selection.location, count), length: 0), characters: count, runs: Array(runs.prefix(TextStyle.runLimit)))
    }
}
