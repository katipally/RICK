import Foundation
import FoundationModels
import RChat
import os

@Generable public enum FileAction: String, Sendable { case search, list, read, write, patch, move, trash, reveal }

@Generable public struct FilesArguments: Sendable {
    public var action: FileAction
    @Guide(description: "File or folder. ~ and relative paths start at home. search: optional folder to search in") public var path: String?
    @Guide(description: "move: destination folder or new path") public var dest: String?
    @Guide(description: "write: full file text") public var text: String?
    @Guide(description: "patch: the text to replace, copied from a read; it must match one place") public var old_text: String?
    @Guide(description: "patch: the replacement text") public var new_text: String?
    @Guide(description: "search: file name words, e.g. resume pdf") public var query: String?
    @Guide(description: "Page offset from a more-available hint") public var offset: Int?
}

/// Resolves model-supplied paths and decides what each action may touch.
struct FilePaths: Sendable {
    var home: URL
    /// Files Rick must not change through a tool, such as its own settings.
    var protected: [URL] = []
    /// The folder of the named agent this turn runs as. Set by the turn from its role, never from model text; the one part of `protected` the turn may use.
    var agentFolder: URL?
    var extraWritable: [URL] = [URL(fileURLWithPath: "/private/tmp"), URL(fileURLWithPath: "/Volumes")]
    /// The user's latest message. A folder or file whose path is written in it is part of the workspace for this turn.
    var userWords = ""
    /// Folders inside `protected` that a read may still reach, such as where a large tool result is saved.
    var readable: [URL] = []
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

    func isSecret(_ url: URL) -> Bool { Self.secretFolders.contains { inside(url, home.appending(path: $0), ignoringCase: true) } }
    func isProtected(_ url: URL) -> Bool { !inAgentFolder(url) && protected.contains { inside(url, $0, ignoringCase: true) } }
    /// Strictly inside: the folder itself is not, so it cannot be moved or trashed.
    func inAgentFolder(_ url: URL) -> Bool { agentFolder.map { Self.canonical(url).path != Self.canonical($0).path && inside(url, $0) } ?? false }

    func checkReadable(_ url: URL) throws {
        if isSecret(url) || isProtected(url) && !readable.contains(where: { inside(url, $0) }) { throw ChatError.invalidRequest("Rick does not read credential folders or its own settings.") }
    }

    /// Shell startup files, launch agents and other dotfiles can run code later, so changing them is a system change.
    /// The workspace is `~/Rick` plus the folders and files the user wrote out in this turn, never home, /tmp or a volume as a whole; any other reversible change asks.
    func changeClass(_ url: URL) -> (risk: Risk, workspace: Bool) {
        let base = Self.canonical(home).path.lowercased(), path = Self.canonical(url).path.lowercased()
        if inAgentFolder(url) { return (.reversibleWrite, true) }
        if path.hasPrefix(base + "/") {
            let first = path.dropFirst(base.count + 1).prefix { $0 != "/" }
            if first.hasPrefix(".") || first == "library" { return (.system, false) }
        }
        return (.reversibleWrite, inWorkspace(url))
    }

    /// O(depth x message length): each ancestor below the broad roots is looked for in the message.
    func inWorkspace(_ url: URL) -> Bool {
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
    func checkChangeable(_ url: URL) throws {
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

public struct FilesTool: Tool, ConcurrentRead, ReadOnlyCall {
    public let name = "files"
    public let description = "Find, read and manage files; use it, not shell, for file work. Search before listing folders. patch for small edits to a file you read, write for new or whole files. Trash never deletes."
    let gate: ToolGate
    let paths: FilePaths
    let process: any ProcessRunning
    let workspace: any Workspacing
    /// Runs Spotlight queries; tests swap in a canned one.
    var spotlight: SpotlightSearch.Source = SpotlightSearch.live
    /// Whether Spotlight answers at all; tests swap in a canned one.
    var spotlightAnswering: @Sendable () async -> Bool = SpotlightSearch.isAnswering
    /// Whether words inside files are searched too.
    var searchInside: @Sendable () async -> Bool = { true }
    /// The words of a PDF, Office or rich text file; tests swap in the in-process reader, since the helper is only in the app.
    var extract: @Sendable (URL) async throws -> ExtractedText = { try await ContentExtractor.extract($0, limit: ContentExtractor.documentLimit) }
    static let writeLimit = 200_000
    static let patchLimit = 2_000_000
    private struct Stamp: Equatable { var size: Int; var modified: Date }
    /// What `read` saw of each file, so a patch can refuse a file that changed since. Rick's own writes and patches refresh it.
    private let stamps = OSAllocatedUnfairLock(initialState: [String: Stamp]())

    public func call(arguments a: FilesArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, a.path ?? a.query ?? "", ask: { try approval(a) }, scope: { scope(a) }) {
            switch a.action {
            case .search: return try await search(a)
            case .list: return try list(try paths.resolve(a.path), a.offset)
            case .read: return try await read(try paths.resolve(a.path), a.offset)
            case .write:
                let url = try paths.resolve(a.path)
                try paths.checkChangeable(url)
                let text = try writable(a)
                let replaced = FileManager.default.fileExists(atPath: url.path)
                try await gate.journal(name, (replaced ? "Overwrite " : "Create ") + url.path, .restoreFile(path: url.path, backup: replaced), backup: replaced ? url : nil)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
                remember(url)
                return "Wrote \(text.utf8.count) bytes to \(url.path)"
            case .patch:
                let url = try paths.resolve(a.path)
                try paths.checkChangeable(url)
                let text = try patched(url, a)
                try await gate.journal(name, "Patch " + url.path, .restoreFile(path: url.path, backup: true), backup: url)
                try Data(text.utf8).write(to: url, options: .atomic)
                remember(url)
                return "Patched \(url.path)"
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

    /// reveal is left out: it brings Finder forward.
    public func isReadOnly(_ a: FilesArguments) -> Bool { [.search, .list, .read].contains(a.action) }

    public func runsUnasked(_ a: FilesArguments) async -> Bool {
        guard [.search, .list, .read].contains(a.action) else { return false }
        return await gate.runsUnasked(name, a.action.rawValue, scope: { scope(a) }, ask: { try approval(a) })
    }

    /// The folder an "Allow for" or "Always" answer covers: the folder a file sits in, the folder itself for a listing or search, and for a move the closest folder holding both ends. O(path depth).
    private func scope(_ a: FilesArguments) -> String? {
        guard let url = try? paths.resolve(a.path ?? "~") else { return nil }
        switch a.action {
        case .search, .list: return url.path
        case .read, .write, .patch, .trash, .reveal: return url.deletingLastPathComponent().path
        case .move:
            guard let (source, target) = try? moveTargets(a) else { return nil }
            let ends = [source, target].map { $0.deletingLastPathComponent().pathComponents }
            let shared = zip(ends[0], ends[1]).prefix { $0 == $1 }.map { $0.0 }
            return NSString.path(withComponents: shared)
        }
    }

    private func approval(_ a: FilesArguments) throws -> ToolGate.Ask? {
        switch a.action {
        case .search, .list, .read, .reveal:
            guard gate.askReads, !paths.inWorkspace((try? paths.resolve(a.path ?? "~")) ?? paths.home) else { return nil }
            return Ask("Read files outside your workspace: \(a.action.rawValue) \(a.path ?? a.query ?? "your home folder")", .read)
        case .write, .patch:
            let url = try paths.resolve(a.path)
            try paths.checkChangeable(url)
            let existing = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
            let summary: String
            if a.action == .patch {
                _ = try patched(url, a)
                summary = "Patch \(url.path): replace \(a.old_text?.count ?? 0) characters with \(a.new_text?.count ?? 0)\n\n" + Page.clip(a.new_text ?? "", 300)
            } else {
                let text = try writable(a)
                summary = "Write \(text.count) characters to \(url.path)" + (existing.map { " (replaces existing \($0) bytes)" } ?? " (new file)") + "\n\n" + Page.clip(text, 300)
            }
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
            let bulk = paths.inWorkspace(url) ? nil : BulkDelete.reason(BulkDelete.items(at: url))
            return Ask("Move to Trash: \(url.path)", paths.changeClass(url).risk == .system ? .system : .destructive, alwaysAsk: bulk)
        }
    }

    private func writable(_ a: FilesArguments) throws -> String {
        guard let text = a.text else { throw ChatError.invalidRequest("Provide text.") }
        guard text.utf8.count <= Self.writeLimit else { throw ChatError.invalidRequest("Text is over \(Self.writeLimit / 1000) KB. Write it in parts.") }
        return text
    }

    /// The whole file with `old_text` replaced by `new_text`. `old_text` must sit in exactly one place: exact first, else ignoring how runs of spaces, tabs and line endings differ. O(file size).
    private func patched(_ url: URL, _ a: FilesArguments) throws -> String {
        guard let old = a.old_text, !old.isEmpty else { throw ChatError.invalidRequest("Provide old_text.") }
        guard let new = a.new_text else { throw ChatError.invalidRequest("Provide new_text.") }
        guard new.utf8.count <= Self.writeLimit else { throw ChatError.invalidRequest("new_text is over \(Self.writeLimit / 1000) KB. Patch in parts.") }
        guard FileManager.default.fileExists(atPath: url.path) else { throw ChatError.invalidRequest("Not found: \(url.path). Use write to create a file.") }
        if let seen = stamps.withLock({ $0[url.path] }), seen != stamp(url) { throw ChatError.invalidRequest("\(url.lastPathComponent) changed since you read it. Read it again, then patch.") }
        guard let data = try? Data(contentsOf: url), data.count <= Self.patchLimit, let text = String(data: data, encoding: .utf8) else {
            throw ChatError.invalidRequest("Only UTF-8 text files up to \(Self.patchLimit / 1_000_000) MB can be patched.")
        }
        let whole = text as NSString
        var spans: [NSRange] = [], from = 0, insert = new
        while spans.count < 2, from < whole.length {
            let hit = whole.range(of: old, options: .literal, range: NSRange(location: from, length: whole.length - from))
            guard hit.location != NSNotFound else { break }
            spans.append(hit); from = hit.location + 1
        }
        if spans.isEmpty {
            let words = old.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            if !words.isEmpty, let loose = try? NSRegularExpression(pattern: words.joined(separator: #"\s+"#)) {
                spans = loose.matches(in: text, range: NSRange(location: 0, length: whole.length)).map(\.range)
                insert = new.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard spans.count == 1 else {
            throw ChatError.invalidRequest(spans.isEmpty ? "old_text was not found; nothing changed. Read the file and copy the text exactly." : "old_text matches more than one place; nothing changed. Include more surrounding lines so it matches one.")
        }
        return whole.replacingCharacters(in: spans[0], with: insert)
    }

    private func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(size: attributes[.size] as? Int ?? 0, modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    private func remember(_ url: URL) {
        let now = stamp(url)
        stamps.withLock { $0[url.path] = now }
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

    private func read(_ url: URL, _ offset: Int?) async throws -> String {
        try paths.checkReadable(url)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ChatError.invalidRequest("Not found: \(url.path)") }
        guard !isFolder.boolValue else { throw ChatError.invalidRequest("This is a folder. Use list.") }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { throw ChatError.invalidRequest("Not a regular file.") }
        if let kind = ContentExtractor.kind(of: url.lastPathComponent), [.pdf, .office, .rich].contains(kind) { return try await readDocument(url, offset) }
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
        remember(url)
        let header = "\(url.path) bytes \(start)-\(end) of \(total)\n"
        return header + text + (end < total ? "\n[more available: \(total - end) bytes left. Call again with offset=\(end)]" : "")
    }

    /// Pages the text of a document the way `read` pages a text file; offsets count UTF-8 bytes of that text.
    private func readDocument(_ url: URL, _ offset: Int?) async throws -> String {
        let document: ExtractedText
        do { document = try await extract(url) } catch let failure as ContentExtractor.Failure {
            switch failure {
            case .skipped(let why), .failed(let why), .unavailable(let why): throw ChatError.invalidRequest("Can’t read the text of this document: \(why).")
            }
        }
        let bytes = Array(document.text.utf8)
        var start = min(max(offset ?? 0, 0), bytes.count)
        start += bytes[start...].prefix(3).prefix { $0 & 0xC0 == 0x80 }.count
        var end = min(start + gate.window(after: url.path), bytes.count)
        while end > start, end < bytes.count, bytes[end] & 0xC0 == 0x80 { end -= 1 }
        let tail = end < bytes.count ? "\n[more available: \(bytes.count - end) bytes left. Call again with offset=\(end)]"
            : document.truncated ? "\n[The document has more text than could be read.]" : ""
        return "\(url.path) text bytes \(start)-\(end) of \(bytes.count)\n" + String(decoding: bytes[start..<end], as: UTF8.self) + tail
    }

    private func search(_ a: FilesArguments) async throws -> String {
        let query = a.query ?? ""
        guard !SpotlightSearch.terms(query).isEmpty else { throw ChatError.invalidRequest("Provide query.") }
        let scope = try a.path.nonEmpty.map { _ in try paths.resolve(a.path) }
        try scope.map(paths.checkReadable)
        let found = await SpotlightSearch(home: paths.home.path, source: spotlight).search(query, under: scope?.path, limit: 400, mode: .thorough, inside: await searchInside())
        var empty = "No files found."
        if found.isEmpty, !(await spotlightAnswering()) { empty += " Spotlight is not answering, so its indexing may be off in System Settings." }
        return Page.lines(found.map(\.path), offset: a.offset, size: 15, empty: empty, limit: gate.window)
    }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
}
