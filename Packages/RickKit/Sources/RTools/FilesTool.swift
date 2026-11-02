import Foundation
import FoundationModels
import RChat

@Generable public enum FileAction: String, Sendable { case search, list, read, write, move, trash, reveal }

@Generable public struct FilesArguments: Sendable {
    public var action: FileAction
    @Guide(description: "File or folder. ~ and relative paths start at home. search: optional folder to search in") public var path: String?
    @Guide(description: "move: destination") public var dest: String?
    @Guide(description: "write: full file text") public var text: String?
    @Guide(description: "search: file name words, e.g. resume pdf") public var query: String?
    @Guide(description: "Page offset from a more-available hint") public var offset: Int?
}

/// Resolves model-supplied paths and decides what each action may touch.
struct FilePaths: Sendable {
    var home: URL
    /// Files Rick must not change through a tool, such as its own settings.
    var protected: [URL] = []
    var extraWritable: [URL] = [URL(fileURLWithPath: "/private/tmp"), URL(fileURLWithPath: "/Volumes")]
    /// The user's latest message. A folder or file whose path is written in it is part of the workspace for this turn.
    var userWords = ""
    var workFolder: URL { home.appending(path: "Rick") }
    static let secretFolders = [".ssh", ".gnupg", ".aws", ".netrc", ".npmrc", ".docker", ".kube", ".config/gh", ".config/gcloud", "Library/Keychains", "Library/Safari", "Library/Cookies", ".rick/browser"]
        + ["Google/Chrome", "Google/Chrome Beta", "Google/Chrome Dev", "Google/Chrome Canary", "Chromium", "Microsoft Edge", "BraveSoftware", "Arc", "Vivaldi", "com.operasoftware.Opera", "Opera Software", "Firefox"].map { "Library/Application Support/" + $0 }

    func resolve(_ raw: String?) throws -> URL {
        guard var path = raw.nonEmpty else { throw ChatError.invalidRequest("Provide path.") }
        if path == "~" || path.hasPrefix("~/") { path = home.path + String(path.dropFirst()) }
        return Self.canonical(URL(fileURLWithPath: path.hasPrefix("/") ? path : home.path + "/" + path))
    }

    /// Symlinks are resolved through the deepest part that exists, so a new file under a symlinked folder lands where it really goes.
    static func canonical(_ url: URL) -> URL {
        var head = url.standardizedFileURL, tail: [String] = []
        while head.path != "/", !FileManager.default.fileExists(atPath: head.path) { tail.append(head.lastPathComponent); head.deleteLastPathComponent() }
        return tail.reversed().reduce(head.resolvingSymlinksInPath()) { $0.appending(path: $1) }
    }

    /// Denylists pass `ignoringCase`: APFS volumes are usually case-insensitive, so `~/.SSH` is `~/.ssh`.
    func inside(_ url: URL, _ root: URL, ignoringCase: Bool = false) -> Bool {
        var path = Self.canonical(url).path, base = Self.canonical(root).path
        if ignoringCase { path = path.lowercased(); base = base.lowercased() }
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    private func isSecret(_ url: URL) -> Bool { Self.secretFolders.contains { inside(url, home.appending(path: $0), ignoringCase: true) } }
    private func isProtected(_ url: URL) -> Bool { protected.contains { inside(url, $0, ignoringCase: true) } }

    func checkReadable(_ url: URL) throws {
        if isSecret(url) || isProtected(url) { throw ChatError.invalidRequest("Rick does not read credential folders or its own settings.") }
    }

    /// Shell startup files, launch agents and other dotfiles can run code later, so changing them is a system change.
    /// The workspace is `~/Rick` plus the folders and files the user wrote out in this turn, never home, /tmp or a volume as a whole; any other reversible change asks.
    func changeClass(_ url: URL) -> (risk: Risk, workspace: Bool) {
        let base = Self.canonical(home).path.lowercased(), path = Self.canonical(url).path.lowercased()
        if path.hasPrefix(base + "/") {
            let first = path.dropFirst(base.count + 1).prefix { $0 != "/" }
            if first.hasPrefix(".") || first == "library" { return (.system, false) }
        }
        return (.reversibleWrite, inWorkspace(url))
    }

    /// O(depth x message length): each ancestor below the broad roots is looked for in the message.
    func inWorkspace(_ url: URL) -> Bool {
        if inside(url, workFolder) { return true }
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
    func checkChangeable(_ url: URL) throws {
        guard url.path != home.path, ([home] + extraWritable).contains(where: { inside(url, $0) }) else {
            throw ChatError.invalidRequest("Rick only changes files inside your home folder, /tmp and /Volumes.")
        }
        if isProtected(url) { throw ChatError.invalidRequest("Rick’s own settings can’t be changed with tools.") }
        if isSecret(url) { throw ChatError.invalidRequest("Rick does not change credential folders.") }
    }
}

public struct FilesTool: Tool {
    public let name = "files"
    public let description = "Find, read and manage files. write, move and trash ask the user. Trash never deletes."
    let gate: ToolGate
    let paths: FilePaths
    let process: any ProcessRunning
    let workspace: any Workspacing
    /// Answers name searches once it has crawled; until then, and for words inside documents, Spotlight does.
    var index: FileIndex?
    static let writeLimit = 200_000

    public func call(arguments a: FilesArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, a.path ?? a.query ?? "", ask: { try approval(a) }) {
            switch a.action {
            case .search: return try await search(a)
            case .list: return try list(try paths.resolve(a.path), a.offset)
            case .read: return try read(try paths.resolve(a.path), a.offset)
            case .write:
                let url = try paths.resolve(a.path)
                try paths.checkChangeable(url)
                let text = try writable(a)
                let replaced = FileManager.default.fileExists(atPath: url.path)
                try await gate.journal(name, (replaced ? "Overwrite " : "Create ") + url.path, .restoreFile(path: url.path, backup: replaced), backup: replaced ? url : nil)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
                return "Wrote \(text.utf8.count) bytes to \(url.path)"
            case .move:
                let (source, target) = try moveTargets(a)
                try await gate.journal(name, "Move \(source.path) to \(target.path)", .moveBack(from: source.path, to: target.path))
                try FileManager.default.moveItem(at: source, to: target)
                return "Moved to \(target.path)"
            case .trash:
                let url = try paths.resolve(a.path)
                try paths.checkChangeable(url)
                guard FileManager.default.fileExists(atPath: url.path) else { throw ChatError.invalidRequest("Not found: \(url.path)") }
                let moved = try await workspace.trash([url])
                if let trashed = moved[url] { try? await gate.journal(name, "Trash \(url.path)", .untrash(original: url.path, trashed: trashed.path)) }
                return "Moved to Trash: \(url.path)"
            case .reveal:
                let url = try paths.resolve(a.path)
                guard FileManager.default.fileExists(atPath: url.path) else { throw ChatError.invalidRequest("Not found: \(url.path)") }
                workspace.reveal(url)
                return "Revealed in Finder: \(url.path)"
            }
        }
    }

    private func approval(_ a: FilesArguments) throws -> ToolGate.Ask? {
        switch a.action {
        case .search, .list, .read, .reveal:
            guard gate.askReads, !paths.inWorkspace((try? paths.resolve(a.path ?? "~")) ?? paths.home) else { return nil }
            return Ask("Read files outside your workspace: \(a.action.rawValue) \(a.path ?? a.query ?? "your home folder")", .read)
        case .write:
            let url = try paths.resolve(a.path)
            try paths.checkChangeable(url)
            let text = try writable(a)
            let existing = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
            let summary = "Write \(text.count) characters to \(url.path)" + (existing.map { " (replaces existing \($0) bytes)" } ?? " (new file)") + "\n\n" + Page.clip(text, 300)
            let kind = paths.changeClass(url)
            // Overwriting is only a reversible write while the journal can keep the old bytes.
            guard let existing, kind.risk == .reversibleWrite, gate.undo.map({ existing > $0.maxFileBytes }) ?? true else { return Ask(summary, kind.risk, workspace: kind.workspace) }
            return Ask(summary, .destructive)
        case .move:
            let (source, target) = try moveTargets(a)
            let kinds = [paths.changeClass(source), paths.changeClass(target)]
            return Ask("Move \(source.path)\nto \(target.path)", kinds.contains { $0.risk == .system } ? .system : .reversibleWrite, workspace: kinds.allSatisfy(\.workspace))
        case .trash:
            let url = try paths.resolve(a.path)
            try paths.checkChangeable(url)
            return Ask("Move to Trash: \(url.path)", paths.changeClass(url).risk == .system ? .system : .destructive)
        }
    }

    private func writable(_ a: FilesArguments) throws -> String {
        guard let text = a.text else { throw ChatError.invalidRequest("Provide text.") }
        guard text.utf8.count <= Self.writeLimit else { throw ChatError.invalidRequest("Text is over \(Self.writeLimit / 1000) KB. Write it in parts.") }
        return text
    }

    private func moveTargets(_ a: FilesArguments) throws -> (URL, URL) {
        let source = try paths.resolve(a.path), requested = try paths.resolve(a.dest)
        try paths.checkChangeable(source)
        var isFolder: ObjCBool = false
        let target = FileManager.default.fileExists(atPath: requested.path, isDirectory: &isFolder) && isFolder.boolValue
            ? requested.appending(path: source.lastPathComponent) : requested
        try paths.checkChangeable(target)
        guard FileManager.default.fileExists(atPath: source.path) else { throw ChatError.invalidRequest("Not found: \(source.path)") }
        guard !FileManager.default.fileExists(atPath: target.path) else { throw ChatError.invalidRequest("Already exists: \(target.path)") }
        return (source, target)
    }

    private func list(_ url: URL, _ offset: Int?) throws -> String {
        try paths.checkReadable(url)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ChatError.invalidRequest("Not found: \(url.path)") }
        guard isFolder.boolValue else { throw ChatError.invalidRequest("Not a folder. Use read.") }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let entries: [URL]
        do { entries = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) }
        catch { throw ChatError.invalidRequest("Can’t open this folder. Allow Rick in System Settings > Privacy & Security > Files and Folders or Full Disk Access.") }
        let lines = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.map { entry -> String in
            let values = try? entry.resourceValues(forKeys: Set(keys))
            return values?.isDirectory == true ? entry.lastPathComponent + "/" : "\(entry.lastPathComponent) (\(values?.fileSize.map { Self.size($0) } ?? "?"))"
        }
        return url.path + "\n" + Page.lines(lines, offset: offset, empty: "(empty folder)", limit: gate.window(after: url.path))
    }

    private func read(_ url: URL, _ offset: Int?) throws -> String {
        try paths.checkReadable(url)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ChatError.invalidRequest("Not found: \(url.path)") }
        guard !isFolder.boolValue else { throw ChatError.invalidRequest("This is a folder. Use list.") }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { throw ChatError.invalidRequest("Not a regular file.") }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw ChatError.invalidRequest("Can’t read this file. Allow Rick in System Settings > Privacy & Security > Files and Folders or Full Disk Access.") }
        defer { try? handle.close() }
        let total = Int((try? handle.seekToEnd()) ?? 0)
        var start = min(max(offset ?? 0, 0), total)
        try handle.seek(toOffset: UInt64(start))
        let room = gate.window(after: url.path)
        var data = (try handle.read(upToCount: room + 4)) ?? Data()
        // An offset inside a UTF-8 character starts at the next whole one.
        let skipped = data.prefix(3).prefix { $0 & 0xC0 == 0x80 }.count
        data = data.dropFirst(skipped); start += skipped
        guard !data.contains(0) else { throw ChatError.invalidRequest("Binary file (\(Self.size(total))). Only text can be read.") }
        var window = data.prefix(room)
        // Drop a character cut by the byte cap; a file that still isn't UTF-8 is not text.
        var text = String(data: window, encoding: .utf8)
        var trim = 0
        while text == nil, trim < 3, !window.isEmpty { window = window.dropLast(); trim += 1; text = String(data: window, encoding: .utf8) }
        guard let text else { throw ChatError.invalidRequest("Not UTF-8 text (\(Self.size(total))).") }
        let end = start + window.count
        let header = "\(url.path) bytes \(start)-\(end) of \(total)\n"
        return header + text + (end < total ? "\n[more available: \(total - end) bytes left. Call again with offset=\(end)]" : "")
    }

    private func search(_ a: FilesArguments) async throws -> String {
        let words = (a.query ?? "").split(whereSeparator: \.isWhitespace).map { String($0.filter { !"\"\\*".contains($0) }.drop { $0 == "-" }) }.filter { !$0.isEmpty }
        guard !words.isEmpty else { throw ChatError.invalidRequest("Provide query.") }
        let scope = try a.path.nonEmpty.map { _ in try paths.resolve(a.path) }
        try scope.map(paths.checkReadable)
        func mdfind(_ query: [String]) async throws -> [String] {
            let result = try await process.run(ProcessSpec("/usr/bin/mdfind", (scope.map { ["-onlyin", $0.path] } ?? []) + query, timeout: .seconds(15), maxBytes: 256 * 1024))
            guard result.status == 0 else { throw ChatError.unavailable("Spotlight search failed. Check that Spotlight indexing is on.") }
            return result.output.split(separator: "\n").map(String.init)
        }
        // File names first (all words, any order); words inside documents only when no name matches.
        let ready = index.flatMap { $0.isReady ? $0 : nil }
        let ranked = await ready?.search(words.joined(separator: " "), under: scope?.path, limit: 400).map(\.path) ?? []
        var found = ranked
        if found.isEmpty, ready?.status.isCapped != false { found = try await mdfind([words.map { "kMDItemFSName == \"*\($0)*\"cd" }.joined(separator: " && ")]) }
        if found.isEmpty { found = try await mdfind(words) }
        let visible = found.filter { path in
            let relative = path.hasPrefix(paths.home.path + "/") ? String(path.dropFirst(paths.home.path.count + 1)) : path
            return !relative.hasPrefix("Library/") && !relative.split(separator: "/").contains { $0.hasPrefix(".") }
        }
        // Index hits stay best first. Spotlight's are newest first among the first 400 hits; at most one stat each.
        let lines = ranked.isEmpty ? visible.prefix(400).map { ($0, ((try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }.map(\.0) : Array(visible.prefix(400))
        return Page.lines(lines, offset: a.offset, size: 15, empty: "No files found.", limit: gate.window)
    }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
}
