import Foundation
import RHome

/// Commands no approval can unlock. They are checked before any policy or prompt.
/// This is a backstop for the worst cases, not a sandbox: a pattern list cannot see through other programs or encodings. What protects the user is the approval card
/// and `ShellClassifier`.
public enum Hardline {
    private static let tools: Set<String> = ["shell", "computer", "mcp", "automation"]
    /// The top-level folders of a home folder that Rick never deletes or moves whole.
    public static let userFolders = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Library"]
    private static let folderNames = userFolders.joined(separator: "|")
    /// The home folder, a top-level folder of it, or a system folder, as a shell word. `rm -rf ~/Downloads/old` is not one: only the folder itself or everything in it.
    private static let roots = #"(?:~|\$HOME|\$\{HOME\}|/Users/[^/\s'"]+)(?:/(?:\#(folderNames)))?|/(?:System|Library|usr|bin|sbin|etc|var|private|Applications|Users|opt)"#
    private static let target = #"(?<=\s)["']?(?:\#(roots))/?\*?["']?(?=\s|$|[;&|)])"#
    private static let removers = #"\b(?:rm|srm|trash|unlink|shred|rmdir)\s+[^\n;&|]*?"#
    private static let hfsRoots = #""[^":]*:Users:[^":]+(?::(?:\#(folderNames)))?:?""#
    private static let patterns: [(reason: String, regex: NSRegularExpression)] = [
        ("deleting the whole disk or home folder", #"\brm\s+(?:-[a-zA-Z]*\s+)*(?:/|~|\$HOME|/\*|~/\*)(?:\s|$)"#),
        ("running as root", #"(?:^|[\s;&|(\\"'`])sudo\b"#),
        ("erasing or formatting a disk", #"\b(?:mkfs(?:\.\w+)?|newfs\w*|diskutil\s+(?:erase|partition|zero|secure))"#),
        ("writing to a raw disk", #"\bdd\b[^\n]*\bof=/dev/(?:r?disk|sd)"#),
        ("a fork bomb", #":\(\)\s*\{\s*:\s*\|\s*:"#),
        ("piping a download into a shell", #"\b(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b"#),
        ("changing system integrity protection", #"\bcsrutil\b"#),
        ("reading keychain secrets", #"\bsecurity\s+(?:dump-keychain|find-(?:generic|internet)-password\b[^\n]*\s-[a-z]*[wg])"#),
        ("recursively opening up permissions on the root", #"\bch(?:mod|own)\s+-R\s+[^\n]*\s/(?:\s|$)"#),
        ("deleting your home folder, a top-level folder of it or a system folder", removers + target),
        ("deleting everything under your home folder or a system folder with find", #"\bfind\s+(?:-[HLPDfxsO]\S*\s+)*["']?(?:\#(roots))/?["']?(?=\s)(?![^\n;&|]*\s-(?:i?name|i?path|i?regex|i?lname|[acm](?:time|min)|size|newer|empty|perm|user)\b)[^\n;&|]*\s-delete\b"#),
        ("moving files into /dev/null", #"\bmv\s+[^\n;&|]*\s/dev/null\b"#),
        ("deleting your home folder or a top-level folder of it from a script", #"\b(?:delete|move)\s+\(?\s*(?:(?:folder|alias|item|file|disk)\s+)?\(?(?:POSIX file\s+)?(?:path to (?:home|\#(folderNames.lowercased())) folder\b|"(?:\#(roots))/?"|\#(hfsRoots))"#)
    ].map { ($0.0, NSRegularExpression.constant($0.1, options: [.caseInsensitive])) }

    /// Why this request is out of bounds, or nil. Only tools that run arbitrary commands are scanned.
    public static func violation(tool: String, text: String) -> String? {
        guard tools.contains(tool) else { return nil }
        return patterns.first { $0.regex.hasMatch(in: text) }?.reason
    }
}
