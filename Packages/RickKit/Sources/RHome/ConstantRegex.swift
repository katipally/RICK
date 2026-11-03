import Foundation

extension NSRegularExpression {
    /// For a pattern written in the source, where a bad one is a typo that stops the first run with the pattern named, not an input to handle.
    public static func constant(_ pattern: String, options: Options = []) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern, options: options) }
        catch { preconditionFailure("Invalid built-in pattern \(pattern): \(error)") }
    }

    public func hasMatch(in text: String) -> Bool { firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
}
