import CoreServices
import Foundation
import GRDB
import Synchronization

/// A names-and-paths index of the user's files in its own SQLite file, kept current by FSEvents.
/// A row is one file or folder; `dev:ino` is its identity, so a move or rename re-paths the row and keeps it.
/// Costs, with N rows, E events, k rows under a moved or removed folder, d entries in a folder:
/// an event is O(log N); a moved folder is O(k log N); a folder reconcile is O(d log N) for what changed and O(d) for what did not; a full crawl is O(N log N).
public actor FileIndex {
    public struct Status: Sendable, Equatable {
        public var isReady = false
        public var entries = 0
        public var isCapped = false
        public var deniedFolders = 0
        public var isRebuilding = false
        /// Names with a vector, and whether the background pass is embedding now. Zero without an embedder or a model.
        public var vectors = 0
        public var isEmbedding = false
    }

    static let schemaVersion = 1
    /// Entries past this are not added; the crawl is breadth first, so the shallow files are the ones kept.
    public static let defaultMaxEntries = 400_000

    let box: Mutex<(pool: DatabasePool, status: Status, roots: [String])>
    let databaseURL: URL
    let rules: FileIndexRules
    let gate: IndexGate
    let maxEntries: Int
    private let currentRoots: @Sendable () -> [String]
    private var dirty: Set<String> = []
    private var latestEvent: UInt64 = 0
    private var savedEvent: UInt64 = 0
    private var rescans: [String] = []
    private var tasks: [Task<Void, Never>] = []
    private var stream: FileEventStream?
    private var wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var entryCount = 0
    /// Set once at the end of `init` (it needs `self` for the pool), then only read.
    nonisolated(unsafe) private(set) var semantic: SemanticIndex?

    public nonisolated var status: Status { box.withLock { $0.status } }
    public nonisolated var isReady: Bool { box.withLock { $0.status.isReady } }
    nonisolated var pool: DatabasePool { box.withLock { $0.pool } }
    nonisolated var roots: [String] { box.withLock { $0.roots } }

    /// A file that cannot be opened or is corrupt is deleted and made again: the index is only a cache of what is on disk.
    public init(database: URL, rules: FileIndexRules, gate: IndexGate = .system, maxEntries: Int = defaultMaxEntries, embedder: (any EntryEmbedder)? = nil, settle: Duration = .seconds(20), roots: @escaping @Sendable () -> [String]) throws {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let (pool, status) = try Self.open(database)
        box = Mutex((pool, status, roots().map(Self.canonical)))
        databaseURL = database
        self.rules = rules
        self.gate = gate
        self.maxEntries = maxEntries
        currentRoots = roots
        if let embedder, let store = VectorStore.open(Self.vectorsURL(database), signature: embedder.signature, dimensions: embedder.dimensions) {
            semantic = SemanticIndex(embedder: embedder, store: store, maxVectors: maxEntries, settle: settle, gate: gate, pool: { [weak self] in self?.pool }) { [weak self] count, embedding in
                self?.box.withLock { $0.status.vectors = count; $0.status.isEmbedding = embedding }
            }
        }
    }

    /// Embedding waits while `isActive` says a chat turn is running, and resumes when `waitForEnd` returns.
    public nonisolated func pauseEmbeddingDuringTurns(isActive: @escaping @Sendable () -> Bool, waitForEnd: @escaping @Sendable () async -> Void) {
        guard let semantic else { return }
        Task { await semantic.pauseDuringTurns(isActive: isActive, waitForEnd: waitForEnd) }
    }

    /// Next to the text index, so a bad vector file is dropped and refilled while the text index stays.
    nonisolated static func vectorsURL(_ database: URL) -> URL {
        database.deletingLastPathComponent().appendingPathComponent(database.deletingPathExtension().lastPathComponent + "-vectors.sqlite")
    }

    /// FSEvents reports real paths, so a root given through a symlink is resolved once. Foundation's own resolver turns `/private/var` back into `/var`.
    nonisolated static func canonical(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// The user's home folder and every local external volume that is mounted now.
    public nonisolated static func defaultRoots(home: String) -> [String] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey]
        let volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []).filter {
            let values = try? $0.resourceValues(forKeys: Set(keys))
            return values?.volumeIsLocal == true && values?.volumeIsInternal == false && values?.volumeIsRootFileSystem == false
        }
        return [home] + volumes.map(\.path)
    }

    /// The index the app runs: the real home folder, Rick's credential and junk rules, and power gating.
    public static func standard(database: URL, embedder: (any EntryEmbedder)? = nil) throws -> FileIndex {
        let home = NSHomeDirectory()
        return try FileIndex(database: database, rules: FileIndexRules(home: home, secretFolders: FilePaths.secretFolders), embedder: embedder, roots: { defaultRoots(home: home) })
    }

    // MARK: - Database

    private static func open(_ url: URL) throws -> (DatabasePool, Status) {
        func attempt() throws -> (DatabasePool, Status) {
            var configuration = Configuration()
            configuration.qos = .utility
            configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA mmap_size = 268435456") }
            let pool = try DatabasePool(path: url.path, configuration: configuration)
            try pool.write { db in
                let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                if version == 0 { try createSchema(db) } else if version != schemaVersion { throw DatabaseError(message: "index schema \(version)") }
                try db.execute(sql: SemanticIndex.tracking)
            }
            let (count, ready) = try pool.read { db in
                (try Int.fetchOne(db, sql: "SELECT count(*) FROM entry") ?? 0, try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'ready'") == "1")
            }
            return (pool, Status(isReady: ready, entries: count))
        }
        if let opened = try? attempt() { return opened }
        removeFiles(url)
        return try attempt()
    }

    private static func removeFiles(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    private static func createSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE entry (id INTEGER PRIMARY KEY, parent_id INTEGER NOT NULL, dev INTEGER NOT NULL, ino INTEGER NOT NULL, path TEXT NOT NULL,
                                name TEXT NOT NULL, size INTEGER NOT NULL, mtime REAL NOT NULL, is_dir INTEGER NOT NULL);
            CREATE UNIQUE INDEX entry_identity ON entry (dev, ino);
            CREATE UNIQUE INDEX entry_path ON entry (path);
            CREATE INDEX entry_parent ON entry (parent_id);
            CREATE VIRTUAL TABLE entry_fts USING fts5(name, folder, tokenize = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'", prefix = '2 3');
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            PRAGMA user_version = \(schemaVersion);
            """)
    }

    /// A failed database call that means the file itself is bad.
    nonisolated func isCorrupt(_ error: Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return [.SQLITE_CORRUPT, .SQLITE_NOTADB, .SQLITE_IOERR].contains(error.extendedResultCode.primaryResultCode)
    }

    /// Drops the file and crawls again; searches fall back to Spotlight until that finishes.
    func rebuild() async {
        guard !status.isRebuilding else { return }
        box.withLock { $0.status = Status(isRebuilding: true) }
        stopWatching()
        tasks.forEach { $0.cancel() }
        tasks = []
        try? pool.close()
        Self.removeFiles(databaseURL)
        guard let (fresh, status) = try? Self.open(databaseURL) else {
            box.withLock { $0.status = Status() }
            return
        }
        entryCount = status.entries
        box.withLock { $0.pool = fresh; $0.status = status }
        dirty = []
        rescans = []
        (latestEvent, savedEvent) = (0, 0)
        await start()
    }

    // MARK: - Lifecycle

    /// Returns at once. The integrity check, the first crawl and the event queue all run at utility priority behind the gate.
    public func start() async {
        guard tasks.isEmpty else { return }
        wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        entryCount = status.entries
        let resume = savedResume()
        // The sampled id is where this run's events begin; the crawl below covers everything older.
        latestEvent = resume ?? UInt64(FSEventsGetCurrentEventId())
        savedEvent = resume ?? 0
        refreshWatching()
        rescans = resume == nil ? roots : []
        wake.continuation.yield()
        let signals = wake.stream
        tasks = [Task(priority: .utility) { [weak self] in
            if let self, await !self.quickCheck() { await self.rebuild(); return }
            for await _ in signals { await self?.drain() }
        }]
        if let semantic {
            await semantic.start()
            if status.isReady { semantic.nudge() }
        }
    }

    public func stop() {
        stopWatching()
        tasks.forEach { $0.cancel() }
        tasks = []
        wake.continuation.finish()
        if let semantic { Task { await semantic.stop() } }
    }

    func quickCheck() -> Bool {
        (try? pool.read { try String.fetchOne($0, sql: "PRAGMA quick_check(1)") }) == "ok"
    }

    /// Call when a volume appears or goes: rows of a root that left are dropped, a new root is crawled, and the watcher is rebuilt.
    public func refreshRoots() {
        let now = currentRoots().map(Self.canonical), old = roots
        for gone in old where !now.contains(gone) { removeSubtree(gone, includingSelf: true) }
        box.withLock { $0.roots = now }
        rescans += now.filter { !old.contains($0) }
        refreshWatching()
        wake.continuation.yield()
    }

    private func refreshWatching() {
        stopWatching()
        stream = FileEventStream(paths: roots, since: latestEvent == 0 ? nil : latestEvent) { [weak self] events in
            Task { await self?.receive(events) }
        }
    }

    private func stopWatching() {
        stream?.stop()
        stream = nil
    }

    /// Events under hidden, Library and junk folders are dropped here, so churn there never wakes the index.
    func receive(_ events: [FileEventStream.Event]) {
        for event in events {
            latestEvent = max(latestEvent, event.id)
            if event.everything {
                rescans += roots
            } else if event.rescan {
                if roots.contains(where: { event.path.hasPrefix($0 + "/") || event.path == $0 }) { rescans.append(event.path) } else { rescans += roots }
            } else if isIndexable(event.path) {
                dirty.insert(event.path)
            }
        }
        wake.continuation.yield()
    }

    func isIndexable(_ path: String) -> Bool {
        guard let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { return false }
        var current = root
        for part in path.dropFirst(root.count + 1).split(separator: "/") {
            current += "/" + part
            if !rules.includes(name: String(part), path: current, isDirectory: true) { return false }
        }
        return true
    }

    // MARK: - Work

    func drain() async {
        while !Task.isCancelled {
            if !rescans.isEmpty {
                let path = rescans.removeFirst()
                await crawl(path)
            } else if !dirty.isEmpty {
                await gate.clear()
                await applyDirty()
            } else {
                saveResume()
                return
            }
        }
    }

    /// The event id to replay from, or nil to crawl: nothing saved, a first crawl that never finished, other roots or volume, or too old.
    func savedResume() -> UInt64? {
        guard status.isReady, let json = try? pool.read({ try String.fetchOne($0, sql: "SELECT value FROM meta WHERE key = 'resume'") }),
              let saved = try? JSONDecoder().decode(EventResume.self, from: Data(json.utf8)),
              saved.isUsable(key: EventResume.key(roots: roots), now: .now) else { return nil }
        return saved.id
    }

    /// Called once every event seen so far has been applied, so the saved id never runs ahead of the rows.
    private func saveResume() {
        guard latestEvent != savedEvent else { return }
        let saved = EventResume.key(roots: roots).map { EventResume(id: latestEvent, key: $0, at: Date.now.timeIntervalSince1970) }
        run { db in
            if let saved, let json = try? JSONEncoder().encode(saved) {
                try db.execute(sql: "INSERT OR REPLACE INTO meta VALUES ('resume', ?)", arguments: [String(decoding: json, as: UTF8.self)])
            } else {
                try db.execute(sql: "DELETE FROM meta WHERE key = 'resume'")
            }
        }
        savedEvent = latestEvent
    }

    /// Reads `paths` as they are on disk now, so events never carry facts: a path that is gone is removed, one that is there is brought up to date.
    func applyDirty() async {
        let batch = Array(dirty.prefix(500))
        dirty.subtract(batch)
        var pending = Pending()
        var newFolders: [String] = []
        run { db in
            for path in batch.sorted() { // parents before children, so a new folder's row exists first
                if let folder = try self.refresh(db, path, &pending) { newFolders.append(folder) }
            }
            try self.flush(db, &pending)
        }
        for folder in newFolders { await crawl(folder) }
        semantic?.nudge()
        await Task.yield()
    }

    /// Reconciles the tree under `start` by breadth first walk. Yields to the user every 64 folders and waits out the gate.
    /// Marks the index ready once a whole root has been walked.
    func crawl(_ start: String) async {
        guard let root = roots.first(where: { start == $0 || start.hasPrefix($0 + "/") }) else { return }
        guard let rootStat = FileStat.lstat(start) else { removeSubtree(start, includingSelf: true); return }
        var queue = [start], next = 0
        var pending = Pending()
        run { db in _ = try self.ensureFolder(db, start, &pending) }
        while next < queue.count, !Task.isCancelled {
            if next % 64 == 0 {
                await gate.clear()
                if !dirty.isEmpty { await applyDirty() }
                try? await Task.sleep(for: .milliseconds(2))
            }
            let folder = queue[next]
            next += 1
            queue += reconcile(folder, rootDevice: rootStat.dev, &pending)
        }
        guard !Task.isCancelled else { return }
        run { db in
            try self.flush(db, &pending)
            if start == root { try db.execute(sql: "INSERT OR REPLACE INTO meta VALUES ('ready', '1')") }
        }
        if start == root { box.withLock { $0.status.isReady = true } }
        semantic?.nudge()
    }

    /// Runs a write; a corrupt file schedules a rebuild instead of failing the caller.
    func run(_ body: (Database) throws -> Void) {
        do { try pool.write(body) } catch {
            if isCorrupt(error) { Task { await rebuild() } }
        }
    }

    func removeSubtree(_ path: String, includingSelf: Bool) {
        run { db in
            try db.execute(sql: "DELETE FROM entry_fts WHERE rowid IN (SELECT id FROM entry WHERE path > ? AND path < ?)", arguments: [path + "/", path + "0"])
            try db.execute(sql: "DELETE FROM entry WHERE path > ? AND path < ?", arguments: [path + "/", path + "0"])
            if includingSelf {
                try db.execute(sql: "DELETE FROM entry_fts WHERE rowid IN (SELECT id FROM entry WHERE path = ?)", arguments: [path])
                try db.execute(sql: "DELETE FROM entry WHERE path = ?", arguments: [path])
            }
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM entry") ?? 0
            self.box.withLock { $0.status.entries = count; $0.status.isCapped = count >= self.maxEntries }
        }
    }
}
