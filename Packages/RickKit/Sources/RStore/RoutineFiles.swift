import Foundation
import GRDB
import RChat
import RCore
import RHome

/// What a person approved for a routine file: the exact shell commands and allowances. `fileHash` holds `RoutineFile.approvalHash`, the hash of the steps and the allow list alone, so editing the prompt or the schedule keeps the approval.
public struct RoutineApproval: Codable, Sendable, Equatable {
    public var fileHash: String
    public var commands: [String]
    public var allow: [String]
    public var ceiling: Risk
    public var approvedAt: Date
    public var surface: String
    public init(fileHash: String, commands: [String], allow: [String], ceiling: Risk, approvedAt: Date, surface: String) {
        self.fileHash = fileHash; self.commands = commands; self.allow = allow; self.ceiling = ceiling; self.approvedAt = approvedAt; self.surface = surface
    }
}

public struct RoutineFilePlan: Sendable, Equatable {
    public var id: String?
    public var file: RoutineFile
    /// The hash of the file this change starts from, nil for a new routine. A write refuses when the file on disk no longer has it.
    public var baseHash: String?
    public var diff: String
    public var isNew: Bool
    /// The file has shell steps or allowances that no approval covers yet.
    public var needsApproval: Bool
    public init(id: String?, file: RoutineFile, baseHash: String?, diff: String, isNew: Bool, needsApproval: Bool) {
        self.id = id; self.file = file; self.baseHash = baseHash; self.diff = diff; self.isNew = isNew; self.needsApproval = needsApproval
    }
}

public struct RoutineFileOutcome: Sendable, Equatable {
    public var id: String
    /// False when the change was queued for the Mac to write.
    public var applied: Bool
    public var path: String?
    public var note: String
    public init(id: String, applied: Bool, path: String?, note: String) { self.id = id; self.applied = applied; self.path = path; self.note = note }
}

public struct RoutineFileSnapshot: Sendable, Equatable {
    public var id: String
    public var path: String?
    public var hash: String?
    public var text: String?
    public var summary: RoutineFileSummary?
    public init(id: String, path: String?, hash: String?, text: String?, summary: RoutineFileSummary?) { self.id = id; self.path = path; self.hash = hash; self.text = text; self.summary = summary }
}

/// Reading and changing routine files, by the Mac itself or, on the phone, as a proposal the Mac applies.
public protocol RoutineFileEditing: Sendable {
    /// Reads `text` as a routine file and says what writing it would change. Throws `RoutineFileFailure` for a file with problems. `id` names the routine it replaces, nil for a new one.
    func plan(_ text: String, replacing id: String?) async throws -> RoutineFilePlan
    func write(_ plan: RoutineFilePlan, recordingApproval: Bool) async throws -> RoutineFileOutcome
    func snapshot(_ id: String) async throws -> RoutineFileSnapshot?
}

/// What changed between two texts, line by line, for a card.
public enum RoutineFileDiff {
    /// Changed lines marked `- ` and `+ `, each with two unchanged lines around it, and `…` where lines are skipped. After `limit` lines it says how many more there are. O(N D) for N lines and D changed lines.
    public static func unified(old: String, new: String, limit: Int = 80) -> String {
        func split(_ text: String) -> [String] { text.isEmpty ? [] : text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
        let (before, after) = (split(old), split(new))
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var lines: [(mark: String, text: String)] = []
        var (i, j) = (0, 0)
        while i < before.count || j < after.count {
            if i < before.count, removed.contains(i) { lines.append(("- ", before[i])); i += 1 }
            else if j < after.count, inserted.contains(j) { lines.append(("+ ", after[j])); j += 1 }
            else { lines.append(("  ", j < after.count ? after[j] : before[i])); i += 1; j += 1 }
        }
        let changed = lines.indices.filter { lines[$0].mark != "  " }
        var shown = Set<Int>()
        for index in changed { shown.formUnion(max(index - 2, 0)...min(index + 2, lines.count - 1)) }
        var out: [String] = [], skipped = false
        for (index, line) in lines.enumerated() {
            if shown.contains(index) { out.append(line.mark + line.text); skipped = false } else if !skipped { out.append("…"); skipped = true }
        }
        guard out.count > limit else { return out.joined(separator: "\n") }
        return (out.prefix(limit) + ["… \(out.count - limit) more lines"]).joined(separator: "\n")
    }
}

/// The routine files on this Mac, and the rows that cache them. The files are the truth: a person edits them, Rick writes them, and every change reaches the rows through `reconcile`.
public actor RoutineFiles: RoutineFileEditing {
    public static let heartbeatID = "hb_main"
    static let maxFiles = 500
    /// A file that disappears is removed only if it is still gone this long later, since an editor that saves atomically deletes and recreates it.
    static let settle: TimeInterval = 2
    /// In-place writes raise no directory event, so a scan also runs on this interval. Reloading an unchanged tree costs one stat per file.
    static let fallback: TimeInterval = 15
    static let heartbeatPath = "HEARTBEAT.md"

    private let store: RoutineStore
    private let database: RickDatabase
    private let home: RickHome
    private let system: @Sendable () -> TimeZone
    private let now: @Sendable () -> Date
    private var seen: [String: Seen] = [:]
    private var absentSince: [String: Date] = [:]
    private var stopping: (@Sendable (TaskID) async throws -> Void)?
    private var watcher: FileWatcher?
    private var recheck: Task<Void, Never>?
    private var scanning = false, scanAgain = false
    private var lastIssues: [RoutineFileIssue] = []

    /// What was last read of a file, so an unchanged one costs a stat and nothing more.
    private struct Seen { var size: Int; var mtime: Int64 }

    public init(store: RoutineStore, database: RickDatabase, home: RickHome, system: @escaping @Sendable () -> TimeZone, now: @escaping @Sendable () -> Date) {
        self.store = store; self.database = database; self.home = home; self.system = system; self.now = now
    }

    private func location(_ path: String) -> URL { home.root.appendingPathComponent(path) }
    private static func newID() -> String { "r_" + UUID().uuidString.prefix(8).lowercased() }

    // MARK: starting

    /// Moves routines that are only rows into files, reads the folder, and watches it. Creates the folder when it is missing, and stays quiet when it cannot. `stopping` ends a task of a routine whose file went away.
    public func start(stopping: @escaping @Sendable (TaskID) async throws -> Void) async {
        #if os(macOS)
        self.stopping = stopping
        do { try FileManager.default.createDirectory(at: home.routines, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { RickLog.error("Could not create the routines folder: \(error.localizedDescription)") }
        await store.useFileTrash { [weak self] id, path in try await self?.trash(id: id, path: path) }
        do { _ = try await RoutineFileMigration.run(store: store, database: database, home: home, system: system(), now: now()) }
        catch { RickLog.error("Could not move routines into files: \(error.localizedDescription)") }
        _ = await reconcile()
        if FileManager.default.fileExists(atPath: home.routines.path) {
            watcher = FileWatcher(url: home.routines, fallback: Self.fallback) { [weak self] in Task { _ = await self?.reconcile() } }
        }
        #endif
    }

    /// Moves a routine's file into `routines/.trash/<name>-<time>.md`, which a person can move back. A file already gone is not an error.
    private func trash(id: String, path: String) throws {
        let source = location(path)
        seen[path] = nil
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let folder = home.routines.appendingPathComponent(".trash", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stem = source.deletingPathExtension().lastPathComponent
        try FileManager.default.moveItem(at: source, to: folder.appendingPathComponent("\(stem)-\(Int(now().timeIntervalSince1970)).md"))
    }

    // MARK: reconcile

    /// Brings the rows in line with the files and returns what is wrong with the folder itself. One scan at a time: a call that comes in during a scan makes it run again.
    /// O(F) stats for F files, then O(bytes) for each file whose size or time changed, and sorting the names O(F log F). A folder that cannot be read changes nothing and deletes nothing.
    public func reconcile() async -> [RoutineFileIssue] {
        if scanning { scanAgain = true; return lastIssues }
        scanning = true
        defer { scanning = false }
        repeat {
            scanAgain = false
            lastIssues = await scan()
        } while scanAgain
        return lastIssues
    }

    private func scan() async -> [RoutineFileIssue] {
        var issues: [RoutineFileIssue] = []
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: home.routines.path) }
        catch { return [RoutineFileIssue(line: nil, message: "Cannot read the routines folder: \(error.localizedDescription)")] }
        var candidates = names.filter { $0.hasSuffix(".md") && !$0.hasPrefix(".") }.sorted().map { "routines/" + $0 }
        if candidates.count > Self.maxFiles {
            issues.append(RoutineFileIssue(line: nil, message: "The routines folder has \(candidates.count) files. Only the first \(Self.maxFiles) are read."))
        }
        // Every name on disk counts as present, so a file left unread never looks deleted.
        var exists = Set(candidates)
        if DiskStat.of(location(Self.heartbeatPath).path) != nil { candidates.append(Self.heartbeatPath); exists.insert(Self.heartbeatPath) }
        var rows: Rows
        do { rows = Rows(try await bindings(), exists: exists) } catch { return issues + [RoutineFileIssue(line: nil, message: error.localizedDescription)] }
        let at = now()
        for path in candidates.enumerated().filter({ $0.offset < Self.maxFiles || $0.element == Self.heartbeatPath }).map(\.element) {
            guard let stat = DiskStat.of(location(path).path) else { continue }
            guard stat.kind == .file else { issues.append(RoutineFileIssue(line: nil, message: "\(path) is not a regular file, so it is skipped.")); continue }
            absentSince[path] = nil
            if let known = seen[path], known.size == stat.size, known.mtime == stat.mtime { continue }
            do { _ = try await ingest(path, stat: stat, rows: &rows, enable: nil) }
            catch { issues.append(RoutineFileIssue(line: nil, message: "\(path): \(error.localizedDescription)")) }
        }
        var waiting = false
        for binding in rows.byPath.values.sorted(by: { $0.path < $1.path }) where !rows.exists.contains(binding.path) {
            let since = absentSince[binding.path] ?? at
            absentSince[binding.path] = since
            guard at.timeIntervalSince(since) >= Self.settle else { waiting = true; continue }
            do {
                try await store.delete(binding.id, stopping: stopping)
                seen[binding.path] = nil
                absentSince[binding.path] = nil
            } catch { issues.append(RoutineFileIssue(line: nil, message: "Could not remove \(binding.path): \(error.localizedDescription)")) }
        }
        if waiting {
            recheck?.cancel()
            recheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.settle + 0.2))
                if !Task.isCancelled { _ = await self?.reconcile() }
            }
        }
        return issues
    }

    /// The rows that are tied to a file.
    private struct Binding { var id: String; var path: String; var hash: String? }

    /// The bindings by path and by id, and which paths exist on disk. A file whose binding names a path that is gone has vanished or been renamed.
    private struct Rows {
        var byPath: [String: Binding] = [:]
        var byID: [String: Binding] = [:]
        var exists: Set<String>
        var gone: [String: Binding] { byPath.filter { !exists.contains($0.key) } }

        init(_ bindings: [Binding], exists: Set<String>) {
            self.exists = exists
            for binding in bindings { byPath[binding.path] = binding; byID[binding.id] = binding }
        }

        mutating func bind(_ id: String, to path: String, hash: String) {
            if let old = byID[id] { byPath[old.path] = nil }
            let binding = Binding(id: id, path: path, hash: hash)
            byPath[path] = binding
            byID[id] = binding
        }
    }

    private func bindings() async throws -> [Binding] {
        try await database.writer.shieldedRead { db in
            try Row.fetchAll(db, sql: "SELECT id, file_path, file_hash FROM routines WHERE file_path IS NOT NULL").map { Binding(id: $0["id"], path: $0["file_path"], hash: $0["file_hash"]) }
        }
    }

    /// Every binding with its file counted as present, for a single file read on its own, so no other row looks renamed.
    private func allRows() async throws -> Rows {
        let all = try await bindings()
        return Rows(all, exists: Set(all.map(\.path)))
    }

    private func rowExists(_ id: String) async throws -> Bool {
        try await database.writer.shieldedRead { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM routines WHERE id = ?)", arguments: [id])! }
    }

    /// Reads one file and caches it in its row. The bytes are read once and feed the hash, the parse and the row, so a run never mixes two versions. A file whose hash the row already has changes nothing.
    /// The row is the one bound to the path; else the one whose id the file names (a rename, or a row waiting for its file); else a vanished one with the same hash (a rename); else a new one.
    @discardableResult
    private func ingest(_ path: String, stat: DiskStat, rows: inout Rows, enable: Bool?, text given: String? = nil) async throws -> Result<RoutineFile, RoutineFileFailure> {
        let heartbeat = path == Self.heartbeatPath
        let fileName = (path as NSString).lastPathComponent
        let oversize = stat.size > RoutineFile.maxBytes
        let data = given.map { Data($0.utf8) } ?? (oversize ? nil : RoutineDisk.read(location(path).path))
        if data == nil, !oversize { throw RoutineError("The file could not be read.") }
        let hash = data.map { FileHash.of($0) } ?? "oversize-\(stat.size)"
        var text = data.flatMap { String(data: $0, encoding: .utf8) }
        var parsed: Result<RoutineFile, RoutineFileFailure>
        if oversize { parsed = .failure(RoutineFileFailure(issues: [RoutineFileIssue(line: nil, message: "A routine file takes at most 64 KB.")])) }
        else if let text { parsed = RoutineFile.parse(text, fileName: fileName, kind: heartbeat ? .heartbeat : .routine) }
        else { parsed = .failure(RoutineFileFailure(issues: [RoutineFileIssue(line: nil, message: "The file is not valid UTF-8 text.")])) }
        if oversize { text = "" }
        let declared = (try? parsed.get())?.id
        var id: String
        if heartbeat { id = Self.heartbeatID }
        else if let bound = rows.byPath[path] { id = bound.id }
        else if let declared, let bound = rows.byID[declared] {
            if rows.gone[bound.path] != nil { id = declared } else {
                id = Self.newID()
                parsed = .failure(RoutineFileFailure(issues: [RoutineFileIssue(line: 2, message: "Another file, \(bound.path), already uses the id \(declared). Remove the id line here.")]))
            }
        }
        else if let declared, try await rowExists(declared) { id = declared }
        else if let renamed = rows.gone.values.first(where: { $0.hash == hash }) { id = renamed.id }
        else { id = declared ?? Self.newID() }
        seen[path] = Seen(size: stat.size, mtime: stat.mtime)
        if rows.byID[id]?.path == path, rows.byID[id]?.hash == hash { return parsed }
        let summary: RoutineFileSummary
        switch parsed {
        case .success(let file):
            let pin = try await approval(of: id)
            summary = file.summary(zone: system(), locale: .current, now: now(), needsApproval: (file.hasShell || !file.allow.isEmpty) && pin?.fileHash != file.approvalHash)
        case .failure(let failure): summary = .broken(kind: heartbeat ? .heartbeat : .routine, fileName: fileName, issues: failure.issues)
        }
        let cached = CachedRoutineFile(path: path, hash: hash, text: text ?? "", summary: summary, file: try? parsed.get())
        try await store.applyFile(id, cached, enabled: enable, now: now(), system: system())
        rows.bind(id, to: path, hash: hash)
        return parsed
    }

    // MARK: reading

    /// The file of routine `id` read fresh from disk, and cached in its row when it differs. Throws `RoutineError` when the routine is not a file, the file is missing, or it has problems.
    public func load(_ id: String) async throws -> RoutineFile {
        guard let path = try await filePath(of: id) else { throw RoutineError("Routine \(id) is not defined by a file.") }
        guard let stat = DiskStat.of(location(path).path), stat.kind == .file else { throw RoutineError("The file \(path) is missing.") }
        var rows = try await allRows()
        switch try await ingest(path, stat: stat, rows: &rows, enable: nil) {
        case .success(let file): return file
        case .failure(let failure): throw RoutineError(failure.message)
        }
    }

    private func filePath(of id: String) async throws -> String? {
        try await database.writer.shieldedRead { db in try String.fetchOne(db, sql: "SELECT file_path FROM routines WHERE id = ?", arguments: [id]) }
    }

    /// The file's address on this Mac, nil when the routine has no file.
    public func url(of id: String) async -> URL? { (try? await filePath(of: id)).map { location($0) } }

    public func snapshot(_ id: String) async throws -> RoutineFileSnapshot? {
        guard let routine = try await store.routine(id) else { return nil }
        guard let file = routine.file, !file.path.isEmpty else { return RoutineFileSnapshot(id: id, path: nil, hash: nil, text: nil, summary: nil) }
        return RoutineFileSnapshot(id: id, path: RoutineFile.tilde(location(file.path).path), hash: file.hash, text: try await store.fileText(of: id), summary: file.summary)
    }

    // MARK: approvals

    public func approval(of id: String) async throws -> RoutineApproval? {
        try await database.writer.shieldedRead { db in
            try Row.fetchOne(db, sql: "SELECT * FROM routine_approvals WHERE routine_id = ?", arguments: [id]).map { row in
                RoutineApproval(fileHash: row["file_hash"], commands: Self.list(row["commands_json"]), allow: Self.list(row["allow_json"]), ceiling: Risk(rawValue: row["ceiling"]) ?? .system, approvedAt: row["approved_at"], surface: row["surface"])
            }
        }
    }

    private static func list(_ json: String) -> [String] { (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [] }

    /// Pins the shell commands and allowances of `file` for routine `id`. A later edit to anything else leaves it standing; an edit to a command or the allow list ends it, since the hash no longer matches.
    /// It is kept here and nowhere else: it covers a routine's own shell steps, never the shell tool, and no other approval or grant.
    public func recordApproval(_ id: String, file: RoutineFile, ceiling: Risk, surface: String) async throws {
        let commands = String(decoding: try JSONEncoder().encode(file.shellCommands), as: UTF8.self), allow = String(decoding: try JSONEncoder().encode(file.allow), as: UTF8.self)
        let (hash, at) = (file.approvalHash, now())
        try await database.writer.shieldedWrite { db in
            try db.execute(sql: """
                INSERT INTO routine_approvals (routine_id, file_hash, commands_json, allow_json, ceiling, approved_at, surface) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (routine_id) DO UPDATE SET file_hash = excluded.file_hash, commands_json = excluded.commands_json, allow_json = excluded.allow_json, ceiling = excluded.ceiling,
                    approved_at = excluded.approved_at, surface = excluded.surface
                """, arguments: [id, hash, commands, allow, ceiling.rawValue, at, surface])
        }
        try await store.setNeedsApproval(id, false)
    }

    // MARK: writing

    public func plan(_ text: String, replacing id: String?) async throws -> RoutineFilePlan {
        let heartbeat = id == Self.heartbeatID
        let current = if let id { try await snapshot(id) } else { nil as RoutineFileSnapshot? }
        let fileName = current?.path.map { ($0 as NSString).lastPathComponent } ?? (heartbeat ? Self.heartbeatPath : "new-routine.md")
        var file = try RoutineFile.parse(text, fileName: fileName, kind: heartbeat ? .heartbeat : .routine).get()
        var chosen = id
        if !heartbeat {
            if let id, let declared = file.id, declared != id { throw RoutineError("The id line must stay \(id), or be left out.") }
            chosen = id ?? file.id ?? Self.newID()
            if id == nil, try await filePath(of: chosen!) != nil { throw RoutineError("A routine with id \(chosen!) already exists. Leave the id line out for a new routine.") }
            if file.id == nil, let newline = text.firstIndex(of: "\n") {
                var written = text
                written.insert(contentsOf: "id: \(chosen!)\n", at: written.index(after: newline))
                file = try RoutineFile.parse(written, fileName: fileName).get()
            }
            if id == nil, try await store.promptRoutineCount() >= RoutineStore.maxRoutines { throw RoutineError("Rick keeps at most \(RoutineStore.maxRoutines) routines. Remove one first.") }
        }
        let pin = if let chosen { try await approval(of: chosen) } else { nil as RoutineApproval? }
        let isNew = current?.hash == nil
        return RoutineFilePlan(id: chosen, file: file, baseHash: current?.hash, diff: RoutineFileDiff.unified(old: current?.text ?? "", new: file.text), isNew: isNew,
                               needsApproval: (file.hasShell || !file.allow.isEmpty) && pin?.fileHash != file.approvalHash)
    }

    /// Writes the planned file atomically (a temporary file renamed into place, owner-only), and caches it in its row in the same call, so the watcher finds nothing left to do.
    /// A new routine starts switched on, since Rick wrote it at someone's request. With `recordingApproval` the shell commands and allowances are pinned.
    public func write(_ plan: RoutineFilePlan, recordingApproval: Bool) async throws -> RoutineFileOutcome {
        guard let id = plan.id else { throw RoutineError("The plan names no routine.") }
        let heartbeat = id == Self.heartbeatID
        try FileManager.default.createDirectory(at: home.routines, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let existing = try await filePath(of: id)
        var path = existing ?? ""
        if let existing {
            let onDisk = RoutineDisk.read(location(existing).path).map { FileHash.of($0) }
            guard onDisk == plan.baseHash else { throw RoutineError("The file changed since it was read. Read it again, then write.") }
            try RoutineDisk.replace(plan.file.text, at: location(existing))
        } else if heartbeat {
            path = Self.heartbeatPath
            guard try RoutineDisk.create(plan.file.text, at: location(path)) else { throw RoutineError("HEARTBEAT.md already exists. Read it, then write the whole file.") }
        } else {
            let slug = RoutineFile.slug(plan.file.name)
            for number in 1...99 {
                path = "routines/" + (number == 1 ? slug : "\(slug)-\(number)") + ".md"
                if try RoutineDisk.create(plan.file.text, at: location(path)) { break }
                if number == 99 { throw RoutineError("There are too many routine files named like \(slug).") }
            }
        }
        guard let stat = DiskStat.of(location(path).path) else { throw RoutineError("The file was written but cannot be read back.") }
        var rows = try await allRows()
        try await ingest(path, stat: stat, rows: &rows, enable: plan.isNew ? true : nil, text: plan.file.text)
        if recordingApproval, plan.file.hasShell || !plan.file.allow.isEmpty { try await recordApproval(id, file: plan.file, ceiling: .system, surface: "tool") }
        return RoutineFileOutcome(id: id, applied: true, path: RoutineFile.tilde(location(path).path), note: "Saved.")
    }

    /// Writes the file the phone proposed for routine `id`, or says why it could not. A proposal made against a file that has changed since is refused, so the phone never overwrites a newer edit.
    /// Either way it is marked handled, so it is not tried again. A shell step or allowance in it still asks for approval before it runs.
    public func applyProposal(_ id: String) async {
        do {
            struct Proposal: Sendable { var text: String?, base: String?, at: Date?, handled: Date?, hash: String? }
            let held = try await database.writer.shieldedRead { db in
                try Row.fetchOne(db, sql: "SELECT proposed_text, proposed_base, proposed_at, proposed_handled_at, file_hash FROM routines WHERE id = ?", arguments: [id])
                    .map { Proposal(text: $0["proposed_text"], base: $0["proposed_base"], at: $0["proposed_at"], handled: $0["proposed_handled_at"], hash: $0["file_hash"]) }
            }
            guard let held, let proposedAt = held.at, (held.handled ?? .distantPast) < proposedAt else { return }
            var failure: String?
            if held.base != held.hash {
                failure = "The file changed on the Mac. Ask again."
            } else if let text = held.text {
                do { _ = try await write(try await plan(text, replacing: id), recordingApproval: false) }
                catch { failure = (error as? RoutineFileFailure)?.message ?? error.localizedDescription }
            } else {
                failure = "The proposal had no file text."
            }
            let (handled, error) = (max(now(), proposedAt), failure)
            try await database.writer.shieldedWrite { db in
                try db.execute(sql: "UPDATE routines SET proposed_handled_at = ?, proposal_error = ? WHERE id = ?", arguments: [handled, error, id])
            }
        } catch {
            RickLog.error("Could not apply the proposed change to routine \(id): \(error.localizedDescription)")
        }
    }
}

// MARK: disk

/// The size, change time and kind of a path, read without following a link.
struct DiskStat: Equatable {
    enum Kind { case file, link, other }
    var kind: Kind
    var size: Int
    var mtime: Int64

    static func of(_ path: String) -> DiskStat? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let kind: Kind = (info.st_mode & S_IFMT) == S_IFREG ? .file : (info.st_mode & S_IFMT) == S_IFLNK ? .link : .other
        return DiskStat(kind: kind, size: Int(info.st_size), mtime: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }
}

/// File reads and writes for routine files. A path that is a link is never followed, and a write is never seen half done.
enum RoutineDisk {
    /// At most `RoutineFile.maxBytes + 1` bytes, nil when the file cannot be opened.
    static func read(_ path: String) -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        return try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).read(upToCount: RoutineFile.maxBytes + 1)
    }

    /// Writes `text` over `url` by renaming a temporary file into place.
    static func replace(_ text: String, at url: URL) throws {
        let temporary = try stage(text, beside: url)
        guard rename(temporary.path, url.path) == 0 else {
            let message = String(cString: strerror(errno))
            unlink(temporary.path)
            throw RoutineError("Could not write \(url.lastPathComponent): \(message)")
        }
    }

    /// Writes `text` to a file that does not exist yet. False when one does, and nothing is overwritten.
    static func create(_ text: String, at url: URL) throws -> Bool {
        let temporary = try stage(text, beside: url)
        defer { unlink(temporary.path) }
        if link(temporary.path, url.path) == 0 { return true }
        if errno == EEXIST { return false }
        throw RoutineError("Could not write \(url.lastPathComponent): \(String(cString: strerror(errno)))")
    }

    private static func stage(_ text: String, beside url: URL) throws -> URL {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw RoutineError("Could not write \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(text.utf8))
            try handle.synchronize()
        } catch {
            unlink(temporary.path)
            throw error
        }
        return temporary
    }
}
