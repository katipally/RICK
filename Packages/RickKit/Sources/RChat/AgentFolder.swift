import Foundation

/// The folder a Claude Code or Codex task works in. Checked before the person is asked and again before launch.
/// Symlinks are followed and names compared without case, because the default Mac volume ignores case.
public enum AgentFolder {
    /// With `approved`, `text` is the path the person approved and must still resolve to itself, so the folder launched is the folder shown.
    public static func resolve(_ text: String?, approved: Bool = false) throws -> String {
        let path = ((text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw ChatError.invalidRequest("Give directory: the absolute path of the project folder the agent works in, such as /Users/me/Projects/app. Ask the user if you do not know it.") }
        let folder = real(path), key = folder.lowercased()
        #if os(macOS)
        let home = real(FileManager.default.homeDirectoryForCurrentUser.path).lowercased()
        #else
        let home = real(URL.homeDirectory.path).lowercased()
        #endif
        let wholeFolders = ["/", "/private", "/volumes", home]
        let trees = ["/system", "/library"] + ["Library", ".ssh", ".gnupg", ".aws", ".config"].map { home + "/" + $0.lowercased() }
        let isRefused = wholeFolders.contains(key) || home.hasPrefix(key + "/") || trees.contains { key == $0 || key.hasPrefix($0 + "/") }
        guard !isRefused else { throw ChatError.invalidRequest("Name the project folder itself. \(folder) is a system, home-level or credentials folder.") }
        let given = URL(fileURLWithPath: path).standardized.path
        guard !approved || given.lowercased() == key else { throw ChatError.invalidRequest("The folder changed after it was approved: \(given) now leads to \(folder). Nothing was started. Ask again.") }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { throw ChatError.invalidRequest("The agent folder must be an existing folder, as an absolute path.") }
        return folder
    }

    private static func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path }
}
