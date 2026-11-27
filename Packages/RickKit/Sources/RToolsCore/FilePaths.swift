import Foundation
import RChat

/// Resolves model-supplied paths and decides what each action may touch.
package struct FilePaths: Sendable {
    package var home: URL
    /// Files Rick must not change through a tool, such as its own settings.
    package var protected: [URL] = []
    /// The folder of the named agent this turn runs as. Set by the turn from its role, never from model text; the one part of `protected` the turn may use.
    package var agentFolder: URL?
    package var extraWritable: [URL] = [URL(fileURLWithPath: "/private/tmp"), URL(fileURLWithPath: "/Volumes")]
    /// The user's latest message. A folder or file whose path is written in it is part of the workspace for this turn.
    package var userWords = ""
    /// Folders inside `protected` that a read may still reach, such as where a large tool result is saved.
    package var readable: [URL] = []

    package init(home: URL, protected: [URL] = [], agentFolder: URL? = nil, userWords: String = "", readable: [URL] = []) {
        self.home = home; self.protected = protected; self.agentFolder = agentFolder; self.userWords = userWords; self.readable = readable
    }

    package var workFolder: URL { home.appending(path: "Rick") }
    package static let secretFolders = [".ssh", ".gnupg", ".aws", ".netrc", ".npmrc", ".docker", ".kube", ".config/gh", ".config/gcloud", "Library/Keychains", "Library/Safari", "Library/Cookies", ".rick/browser"]
        + ["Google/Chrome", "Google/Chrome Beta", "Google/Chrome Dev", "Google/Chrome Canary", "Chromium", "Microsoft Edge", "BraveSoftware", "Arc", "Vivaldi", "com.operasoftware.Opera", "Opera Software", "Firefox"].map { "Library/Application Support/" + $0 }

    package func resolve(_ raw: String?) throws -> URL {
        guard var path = raw.nonEmpty else { throw ChatError.invalidRequest("Provide path.") }
        if path == "~" || path.hasPrefix("~/") { path = home.path + String(path.dropFirst()) }
        return Self.canonical(URL(fileURLWithPath: path.hasPrefix("/") ? path : home.path + "/" + path))
    }

    /// Symlinks are resolved through the deepest part that exists, so a new file under a symlinked folder lands where it really goes.
    package static func canonical(_ url: URL) -> URL {
        var head = url.standardizedFileURL, tail: [String] = []
        while head.path != "/", !FileManager.default.fileExists(atPath: head.path) { tail.append(head.lastPathComponent); head.deleteLastPathComponent() }
        return tail.reversed().reduce(head.resolvingSymlinksInPath()) { $0.appending(path: $1) }
    }

    /// Denylists pass `ignoringCase`: APFS volumes are usually case-insensitive, so `~/.SSH` is `~/.ssh`.
    package func inside(_ url: URL, _ root: URL, ignoringCase: Bool = false) -> Bool {
        var path = Self.canonical(url).path, base = Self.canonical(root).path
        if ignoringCase { path = path.lowercased(); base = base.lowercased() }
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    package func isSecret(_ url: URL) -> Bool { Self.secretFolders.contains { inside(url, home.appending(path: $0), ignoringCase: true) } }
    package func isProtected(_ url: URL) -> Bool { !inAgentFolder(url) && protected.contains { inside(url, $0, ignoringCase: true) } }
    /// Strictly inside: the folder itself is not, so it cannot be moved or trashed.
    package func inAgentFolder(_ url: URL) -> Bool { agentFolder.map { Self.canonical(url).path != Self.canonical($0).path && inside(url, $0) } ?? false }

    package func checkReadable(_ url: URL) throws {
        if isSecret(url) || isProtected(url) && !readable.contains(where: { inside(url, $0) }) { throw ChatError.invalidRequest("Rick does not read credential folders or its own settings.") }
    }

    /// Shell startup files, launch agents and other dotfiles can run code later, so changing them is a system change.
    /// The workspace is `~/Rick` plus the folders and files the user wrote out in this turn, never home, /tmp or a volume as a whole; any other reversible change asks.
    package func changeClass(_ url: URL) -> (risk: Risk, workspace: Bool) {
        let base = Self.canonical(home).path.lowercased(), path = Self.canonical(url).path.lowercased()
        if inAgentFolder(url) { return (.reversibleWrite, true) }
        if path.hasPrefix(base + "/") {
            let first = path.dropFirst(base.count + 1).prefix { $0 != "/" }
            if first.hasPrefix(".") || first == "library" { return (.system, false) }
        }
        return (.reversibleWrite, inWorkspace(url))
    }

    /// O(depth x message length): each ancestor below the broad roots is looked for in the message.
    package func inWorkspace(_ url: URL) -> Bool {
        if inside(url, workFolder) || inAgentFolder(url) { return true }
        let broad = Set(([home, URL(fileURLWithPath: "/")] + extraWritable).map { Self.canonical($0).path })
        let homePath = Self.canonical(home).path
        var folder = Self.canonical(url)
        while !broad.contains(folder.path) {
            let tilde = folder.path.hasPrefix(homePath + "/") ? "~" + folder.path.dropFirst(homePath.count) : nil
            if written(folder.path) || tilde.map(written) == true { return true }
            folder.deleteLastPathComponent()
        }
        return false
    }

    /// A match counts only as a whole path, so `~/Doc` is not `~/Documents` and `~/a` is not `~/a/b`.
    private func written(_ path: String) -> Bool {
        let word = { (c: Character) in c.isLetter || c.isNumber || "/_-".contains(c) }
        var from = userWords.startIndex
        while let hit = userWords.range(of: path, range: from..<userWords.endIndex) {
            let before = hit.lowerBound == userWords.startIndex ? nil : userWords[userWords.index(before: hit.lowerBound)]
            let after = hit.upperBound == userWords.endIndex ? nil : userWords[hit.upperBound]
            let next = after == "." ? userWords[hit.upperBound...].dropFirst().first : nil
            if before.map({ !word($0) && $0 != "." }) ?? true, after.map({ !word($0) && !($0 == "." && next.map(word) == true) }) ?? true { return true }
            from = hit.upperBound
        }
        return false
    }

    /// Writes, moves and trashing stay in the user's home, /tmp and mounted volumes, and out of Rick's own config.
    package func checkChangeable(_ url: URL) throws {
        guard url.path != home.path, ([home] + extraWritable).contains(where: { inside(url, $0) }) else {
            throw ChatError.invalidRequest("Rick only changes files inside your home folder, /tmp and /Volumes.")
        }
        if let agentFolder, Self.canonical(url).path == Self.canonical(agentFolder).path { throw ChatError.invalidRequest("Your own folder can’t be moved or trashed.") }
        if isProtected(url) { throw ChatError.invalidRequest("Rick’s own settings can’t be changed with tools.") }
        if Hardline.userFolders.contains(where: { Self.canonical(home.appending(path: $0)).path.lowercased() == Self.canonical(url).path.lowercased() }) {
            throw ChatError.invalidRequest("Rick never moves or trashes a top-level folder of your home, such as Documents. Work inside it instead.")
        }
        var info = stat()
        if lstat(Self.canonical(url).path, &info) == 0, info.st_flags & UInt32(UF_IMMUTABLE) != 0 { throw ChatError.invalidRequest("\(url.lastPathComponent) is locked and can’t be changed.") }
        if isSecret(url) { throw ChatError.invalidRequest("Rick does not change credential folders.") }
    }
}
